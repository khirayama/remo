import { Hono, type Context } from "hono";
import type { AppContext } from "./auth";
import { DB_NOW_MS } from "./db-clock";

export const photoRoutes = new Hono<AppContext>();
// Record ids are client-generated and may contain any character except the
// R2 key separator, which would let one record's prefix cover another's.
export const idPattern = /^[^/]{1,120}$/;
export const digestPattern = /^[a-f0-9]{64}$/;
// How far R2's upload time may be from the Worker's clock.
const MAX_CLOCK_DIFFERENCE_MS = 5 * 60 * 1000;
const maxBytes = 160_000;
// Previews one record can hold, and previews one account can hold in total
// (about 16 GB at the size limit).
const MAX_PREVIEWS_PER_EVENT = 1_000;
export const MAX_PREVIEWS_PER_USER = 100_000;
// How long uploads under a prefix wait after the cleanup job started removing
// images there. It has to outlast one R2 deletion and the time an upload takes
// from storing its image to recording it.
export const CLEANUP_LOCK_MS = 2 * 60 * 1000;
// An image is recorded within the request that stored it. One that is still
// unrecorded after this belongs to nothing, whatever the clocks said.
export const UNRECORDED_GRACE_MS = 10 * 60 * 1000;

/** SQL: the cleanup job is removing images under this record. ?1 user, ?2 record, `digest` an expression. */
const cleanupLocked = (digest: string) => `EXISTS (SELECT 1 FROM photo_cleanup_lock WHERE locked_until > ${DB_NOW_MS}
  AND prefix IN (?1 || '/', ?1 || '/' || ?2 || '/', ?1 || '/' || ?2 || '/' || ${digest} || '.jpg'))`;

export const IMAGE_HEADERS = {
  "Content-Type": "image/jpeg",
  "Cache-Control": "private, max-age=86400",
  "X-Content-Type-Options": "nosniff",
  "Content-Security-Policy": "default-src 'none'",
};

function key(userId: string, eventId: string, digest: string) {
  return `${userId}/${eventId}/${digest}.jpg`;
}

// The frames and the clip of a video (lib/videos.ts) lie under its record too,
// so whatever removes a record's previews covers them.
export function frameKey(userId: string, eventId: string, poster: string, positionMs: number, digest: string) {
  return `${userId}/${eventId}/${poster}/${positionMs}-${digest}.jpg`;
}

export function clipKey(userId: string, eventId: string, poster: string, digest: string) {
  return `${userId}/${eventId}/${poster}/${digest}.mp4`;
}

/**
 * Queues an R2 prefix (or a single key) for purgePhotoCleanup, which never
 * removes an image that photo_preview (or a video table) lists. With `before` it also keeps
 * objects uploaded since that time, which covers an image uploaded again but
 * not yet recorded; null sets no time bound. A request for a prefix already
 * queued widens it and restarts its scan.
 */
export function queuePhotoCleanup(db: D1Database, prefix: string, before: number | null): D1PreparedStatement {
  return db.prepare(
    `INSERT INTO photo_cleanup (prefix, before_ms) VALUES (?1, ?2)
     ON CONFLICT(prefix) DO UPDATE SET
       before_ms = CASE WHEN excluded.before_ms IS NULL OR photo_cleanup.before_ms IS NULL THEN NULL
         ELSE MAX(photo_cleanup.before_ms, excluded.before_ms) END,
       start_after = NULL`,
  ).bind(prefix, before);
}

// Both statements run in one batch. The first adds rows only while the record
// exists and the account and the record are under their limits, and the second
// adds what the first inserted (changes()) to the counter, so concurrent
// uploads cannot both pass a check made before either was counted, and an
// upload that a deletion overtook does not list its image again. Nothing is
// recorded while the cleanup job removes images there.
function recordPreviews(db: D1Database, userId: string, eventId: string, digests: string[]): D1PreparedStatement[] {
  return [
    db.prepare(
      `INSERT OR IGNORE INTO photo_preview (user_id, event_id, digest)
       SELECT ?1, ?2, value FROM json_each(?3)
       WHERE EXISTS (SELECT 1 FROM life_event WHERE user_id = ?1 AND id = ?2 AND source = 'photo' AND deleted_at IS NULL)
         AND NOT ${cleanupLocked("value")}
       LIMIT MAX(0, MIN(
         ?4 - COALESCE((SELECT preview_count FROM user_sync_state WHERE user_id = ?1), 0),
         ?5 - (SELECT COUNT(*) FROM photo_preview WHERE user_id = ?1 AND event_id = ?2)))`,
    ).bind(userId, eventId, JSON.stringify(digests), MAX_PREVIEWS_PER_USER, MAX_PREVIEWS_PER_EVENT),
    db.prepare(
      `INSERT INTO user_sync_state (user_id, preview_count) VALUES (?1, changes())
       ON CONFLICT(user_id) DO UPDATE SET preview_count = preview_count + excluded.preview_count`,
    ).bind(userId),
  ];
}

/**
 * The digests of a photo record's previews. The caller has checked that the
 * record exists and belongs to the user.
 */
export async function listPreviews(db: D1Database, bucket: R2Bucket, userId: string, eventId: string): Promise<string[]> {
  const recorded = async () => (await db.prepare(
    "SELECT digest FROM photo_preview WHERE user_id = ?1 AND event_id = ?2 ORDER BY digest LIMIT 1000",
  ).bind(userId, eventId).all<{ digest: string }>()).results.map((row) => row.digest);
  const digests = await recorded();
  if (digests.length) return digests;

  // Images uploaded before photo_preview existed: list R2 once and record them.
  const prefix = `${userId}/${eventId}/`;
  // An image the cleanup job is about to remove must not be listed again.
  const { results: cleanup } = await db.prepare(
    `SELECT prefix, before_ms FROM photo_cleanup
     WHERE before_ms IS NOT NULL AND (prefix IN (?1, ?2) OR (prefix > ?2 AND prefix < ?3))`,
  ).bind(`${userId}/`, prefix, `${userId}/${eventId}0`).all<{ prefix: string; before_ms: number }>();
  const queued = (object: R2Object) => cleanup.some((row) =>
    object.key.startsWith(row.prefix) && object.uploaded.getTime() < row.before_ms + MAX_CLOCK_DIFFERENCE_MS);
  const photos: string[] = [];
  let cursor: string | undefined;
  do {
    const page = await bucket.list({ prefix, cursor, limit: 1000 });
    photos.push(...page.objects.filter((object) => !queued(object))
      .map((object) => object.key.slice(prefix.length, -4)).filter((digest) => digestPattern.test(digest)));
    cursor = page.truncated ? page.cursor : undefined;
  } while (cursor && photos.length < MAX_PREVIEWS_PER_EVENT);
  if (!photos.length) return [];
  const [inserted] = await db.batch(recordPreviews(db, userId, eventId, photos.slice(0, MAX_PREVIEWS_PER_EVENT)));
  if ((inserted?.meta.changes ?? 0) === photos.length) return photos.sort();
  // The limits left room for only some of them.
  return recorded();
}

/** One preview's JPEG. The caller took the digest from listPreviews. */
export function readPreview(bucket: R2Bucket, userId: string, eventId: string, digest: string): Promise<R2ObjectBody | null> {
  return bucket.get(key(userId, eventId, digest));
}

/** The JPEG a request uploads, checked for its size and digest, or the response that refuses it. */
export async function readJpegBody(c: Context<AppContext>, digest: string): Promise<Uint8Array | Response> {
  if (c.req.header("content-type")?.split(";")[0] !== "image/jpeg") return c.json({ error: { code: "invalid_type" } }, 415);
  const declaredLength = c.req.header("content-length");
  if (declaredLength && Number(declaredLength) > maxBytes) return c.json({ error: { code: "invalid_size" } }, 413);
  const reader = c.req.raw.body?.getReader();
  if (!reader) return c.json({ error: { code: "invalid_image" } }, 400);
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    total += value.byteLength;
    if (total > maxBytes) {
      await reader.cancel();
      return c.json({ error: { code: "invalid_size" } }, 413);
    }
    chunks.push(value);
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
  if (total < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8) {
    return c.json({ error: { code: "invalid_image" } }, 400);
  }
  const hash = await crypto.subtle.digest("SHA-256", bytes);
  const actual = Array.from(new Uint8Array(hash), (byte) => byte.toString(16).padStart(2, "0")).join("");
  if (actual !== digest) return c.json({ error: { code: "invalid_digest" } }, 400);
  return bytes;
}

async function photoEvent(c: Context<AppContext>, eventId: string) {
  if (!idPattern.test(eventId)) return false;
  const row = await c.env.DB.prepare(
    "SELECT 1 FROM life_event WHERE user_id = ?1 AND id = ?2 AND source = 'photo' AND deleted_at IS NULL",
  ).bind(c.get("user").id, eventId).first();
  return row !== null;
}

photoRoutes.get("/photos/:eventId", async (c) => {
  const eventId = c.req.param("eventId");
  if (!await photoEvent(c, eventId)) return c.json({ error: { code: "not_found" } }, 404);
  return c.json({ data: await listPreviews(c.env.DB, c.env.PHOTO_PREVIEWS, c.get("user").id, eventId) });
});

photoRoutes.get("/photos/:eventId/:digest", async (c) => {
  const { eventId, digest } = c.req.param();
  // A preview dropped from its record is no longer served, even while its image waits for the cleanup job.
  const listed = digestPattern.test(digest) && await photoEvent(c, eventId) && await c.env.DB.prepare(
    "SELECT 1 FROM photo_preview WHERE user_id = ?1 AND event_id = ?2 AND digest = ?3",
  ).bind(c.get("user").id, eventId, digest).first();
  if (!listed) return c.json({ error: { code: "not_found" } }, 404);
  const object = await readPreview(c.env.PHOTO_PREVIEWS, c.get("user").id, eventId, digest);
  if (!object) return c.json({ error: { code: "not_found" } }, 404);
  return new Response(object.body, { headers: IMAGE_HEADERS });
});

photoRoutes.put("/photos/:eventId/:digest", async (c) => {
  const { eventId, digest } = c.req.param();
  if (!digestPattern.test(digest)) return c.json({ error: { code: "invalid_digest" } }, 400);
  if (!await photoEvent(c, eventId)) return c.json({ error: { code: "not_found" } }, 404);
  const bytes = await readJpegBody(c, digest);
  if (bytes instanceof Response) return bytes;
  const userId = c.get("user").id;
  const usage = await c.env.DB.prepare(
    `SELECT
       (SELECT preview_count FROM user_sync_state WHERE user_id = ?1) AS total,
       (SELECT COUNT(*) FROM photo_preview WHERE user_id = ?1 AND event_id = ?2) AS event_total,
       EXISTS (SELECT 1 FROM photo_preview WHERE user_id = ?1 AND event_id = ?2 AND digest = ?3) AS stored`,
  ).bind(userId, eventId, digest).first<{ total: number | null; event_total: number; stored: number }>();
  if (usage?.stored) return c.body(null, 204);
  if ((usage?.total ?? 0) >= MAX_PREVIEWS_PER_USER || (usage?.event_total ?? 0) >= MAX_PREVIEWS_PER_EVENT) {
    return c.json({ error: { code: "storage_limit", message: "The photo preview limit has been reached" } }, 507);
  }
  const objectKey = key(userId, eventId, digest);
  const object = await c.env.PHOTO_PREVIEWS.put(objectKey, bytes, { httpMetadata: { contentType: "image/jpeg" } });
  // R2's own upload time, so only this copy (and none uploaded later) is removed.
  const uploadedAt = object?.uploaded.getTime() ?? Date.now();
  // The check above only saves an R2 write; the limits hold in recordPreviews.
  // An image it turns away is queued for removal, unless another request
  // recorded the same one meanwhile.
  const notRecorded = "NOT EXISTS (SELECT 1 FROM photo_preview WHERE user_id = ?1 AND event_id = ?2 AND digest = ?3)";
  const [inserted] = await c.env.DB.batch([
    ...recordPreviews(c.env.DB, userId, eventId, [digest]),
    c.env.DB.prepare(
      `INSERT INTO photo_cleanup (prefix, before_ms) SELECT ?4, ?5 WHERE ${notRecorded}
       ON CONFLICT(prefix) DO UPDATE SET before_ms = MAX(photo_cleanup.before_ms, excluded.before_ms), start_after = NULL`,
    ).bind(userId, eventId, digest, objectKey, uploadedAt + 1),
  ]);
  if (inserted?.meta.changes) return c.body(null, 204);
  const stored = await c.env.DB.prepare(`SELECT ${notRecorded} AS missing, ${cleanupLocked("?3")} AS locked`)
    .bind(userId, eventId, digest).first<{ missing: number; locked: number }>();
  if (!stored?.missing) return c.body(null, 204);
  // The record was deleted while its image was being stored.
  if (!await photoEvent(c, eventId)) return c.json({ error: { code: "not_found" } }, 404);
  if (stored.locked) {
    return c.json({ error: { code: "cleanup_running", message: "Older images of this record are being removed. Try again." } }, 503, {
      "Retry-After": String(CLEANUP_LOCK_MS / 1000),
    });
  }
  return c.json({ error: { code: "storage_limit", message: "The photo preview limit has been reached" } }, 507);
});

// The device that owns a record sends the previews of the photos it still
// contains. Every other preview of the record belongs to a photo that was
// deleted from the library or moved to another record: it is removed here from
// the list and queued for the cleanup job to remove from R2, so a deleted photo
// does not stay in the backup. Deleting from R2 in this request could remove an
// image another request is uploading and recording again at the same moment.
photoRoutes.put("/photos/:eventId", async (c) => {
  const eventId = c.req.param("eventId");
  if (!await photoEvent(c, eventId)) return c.json({ error: { code: "not_found" } }, 404);
  const body = await c.req.json<{ digests?: unknown }>().catch(() => null);
  const digests = body?.digests;
  if (!Array.isArray(digests) || digests.length > MAX_PREVIEWS_PER_EVENT
    || !digests.every((digest): digest is string => typeof digest === "string" && digestPattern.test(digest))) {
    return c.json({ error: { code: "invalid_manifest", message: "digests must be a list of SHA-256 hex digests" } }, 400);
  }
  const userId = c.get("user").id;
  const keep = new Set(digests);
  const { results } = await c.env.DB.prepare(
    "SELECT digest FROM photo_preview WHERE user_id = ?1 AND event_id = ?2 ORDER BY digest LIMIT ?3",
  ).bind(userId, eventId, MAX_PREVIEWS_PER_EVENT + 1).all<{ digest: string }>();
  const stale = results.map((row) => row.digest).filter((digest) => !keep.has(digest));
  const removedAt = Date.now();
  for (let index = 0; index < stale.length; index += 50) {
    const group = stale.slice(index, index + 50);
    const placeholders = group.map((_, offset) => `?${offset + 3}`).join(", ");
    // The rows go first: once they are gone the images are no longer listed.
    // The record is queued in the same transaction, once for all its dropped
    // images: the cleanup job keeps every image photo_preview still lists.
    await c.env.DB.batch([
      c.env.DB.prepare(
        `UPDATE user_sync_state SET preview_count = MAX(0, preview_count
           - (SELECT COUNT(*) FROM photo_preview WHERE user_id = ?1 AND event_id = ?2 AND digest IN (${placeholders})))
         WHERE user_id = ?1`,
      ).bind(userId, eventId, ...group),
      c.env.DB.prepare(`DELETE FROM photo_preview WHERE user_id = ?1 AND event_id = ?2 AND digest IN (${placeholders})`)
        .bind(userId, eventId, ...group),
      queuePhotoCleanup(c.env.DB, `${userId}/${eventId}/`, removedAt),
    ]);
  }
  return c.json({ data: { removed: stale.length } });
});

// Prefixes handled per scheduled run, and R2 list pages per prefix. The job
// runs hourly, so a large deletion is cleared within a day instead of
// accumulating; a prefix with more objects resumes after its last key.
const CLEANUP_PREFIXES_PER_RUN = 100;
const CLEANUP_PAGES_PER_PREFIX = 10;

type CleanupRow = { prefix: string; before_ms: number | null; start_after: string | null };

const objectKeyPattern = /^([^/]+)\/([^/]+)\/([a-f0-9]{64})\.jpg$/;
const frameKeyPattern = /^([^/]+)\/([^/]+)\/([a-f0-9]{64})\/(\d+)-([a-f0-9]{64})\.jpg$/;
const clipKeyPattern = /^([^/]+)\/([^/]+)\/([a-f0-9]{64})\/([a-f0-9]{64})\.mp4$/;

/**
 * The keys among [keys] that photo_preview, video_frame or video_clip lists.
 * The same image can be uploaded and recorded again after it was queued, and
 * the Worker's clock against R2's upload time cannot tell that reliably.
 */
async function recordedKeys(db: D1Database, keys: string[]): Promise<Set<string>> {
  const recorded = new Set<string>();
  // CROSS JOIN keeps the listed keys as the outer loop: one index lookup each.
  const collect = async (pattern: RegExp, table: string, columns: string[]) => {
    const parts = keys.flatMap((objectKey) => {
      const match = pattern.exec(objectKey);
      return match ? [[objectKey, ...match.slice(1)]] : [];
    });
    if (!parts.length) return;
    const matches = columns.map((column, index) =>
      `t.${column} = ${column === "position_ms" ? `CAST(json_extract(item.value, '$[${index + 1}]') AS INTEGER)` : `json_extract(item.value, '$[${index + 1}]')`}`);
    const { results } = await db.prepare(
      `SELECT json_extract(item.value, '$[0]') AS object_key FROM json_each(?1) AS item CROSS JOIN ${table} AS t ON ${matches.join(" AND ")}`,
    ).bind(JSON.stringify(parts)).all<{ object_key: string }>();
    for (const row of results) recorded.add(row.object_key);
  };
  await collect(objectKeyPattern, "photo_preview", ["user_id", "event_id", "digest"]);
  await collect(frameKeyPattern, "video_frame", ["user_id", "event_id", "poster", "position_ms", "digest"]);
  await collect(clipKeyPattern, "video_clip", ["user_id", "event_id", "poster", "digest"]);
  return recorded;
}

export async function purgePhotoCleanup(db: D1Database, bucket: R2Bucket): Promise<number> {
  await db.prepare(`DELETE FROM photo_cleanup_lock WHERE locked_until <= ${DB_NOW_MS}`).run();
  const { results } = await db.prepare("SELECT prefix, before_ms, start_after FROM photo_cleanup LIMIT ?1")
    .bind(CLEANUP_PREFIXES_PER_RUN).all<CleanupRow>();
  for (const { prefix, before_ms: before, start_after: startAfter } of results) {
    // Only the request that was read is finished or advanced here: one queued
    // for the same prefix meanwhile (a later deletion) changed before_ms.
    const finish = () => db.prepare("DELETE FROM photo_cleanup WHERE prefix = ?1 AND before_ms IS ?2").bind(prefix, before).run();
    const parts = prefix.split("/");
    if (before === null && parts.length === 3 && parts[1]) {
      const active = await db.prepare("SELECT 1 FROM life_event WHERE user_id = ?1 AND id = ?2 AND deleted_at IS NULL")
        .bind(parts[0], parts[1]).first();
      if (active) {
        await finish();
        continue;
      }
    }
    let cursor: string | undefined;
    let lastKey = startAfter;
    // The key before the first image that may still be recorded: the next run
    // looks at it again.
    let resumeAt: string | null | undefined;
    let done = false;
    for (let pageNumber = 0; pageNumber < CLEANUP_PAGES_PER_PREFIX; pageNumber += 1) {
      const page = await bucket.list({
        prefix,
        limit: 1000,
        ...(cursor ? { cursor } : startAfter ? { startAfter } : {}),
      });
      const recorded = await recordedKeys(db, page.objects.map((object) => object.key));
      const orphanedBefore = Date.now() - UNRECORDED_GRACE_MS;
      const removable: string[] = [];
      for (const object of page.objects) {
        if (!recorded.has(object.key)) {
          const uploaded = object.uploaded.getTime();
          if (before === null || uploaded < before || uploaded < orphanedBefore) removable.push(object.key);
          else if (resumeAt === undefined) resumeAt = lastKey;
        }
        lastKey = object.key;
      }
      if (removable.length) {
        await db.prepare(
          `INSERT INTO photo_cleanup_lock (prefix, locked_until) VALUES (?1, ${DB_NOW_MS} + ?2)
           ON CONFLICT(prefix) DO UPDATE SET locked_until = excluded.locked_until`,
        ).bind(prefix, CLEANUP_LOCK_MS).run();
        // Recorded before the lock: read again. After it nothing can be.
        const kept = await recordedKeys(db, removable);
        const orphans = removable.filter((objectKey) => !kept.has(objectKey));
        if (orphans.length) await bucket.delete(orphans);
      }
      if (!page.truncated) {
        done = true;
        break;
      }
      cursor = page.cursor;
    }
    if (done && resumeAt === undefined) await finish();
    else {
      await db.prepare("UPDATE photo_cleanup SET start_after = ?3 WHERE prefix = ?1 AND before_ms IS ?2")
        .bind(prefix, before, resumeAt === undefined ? lastKey : resumeAt).run();
    }
  }
  return results.length;
}
