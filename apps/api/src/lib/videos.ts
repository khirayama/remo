import { Hono, type Context } from "hono";
import type { AppContext } from "./auth";
import { DB_NOW_MS } from "./db-clock";
import { CLEANUP_LOCK_MS, clipKey, digestPattern, frameKey, idPattern, IMAGE_HEADERS, readJpegBody } from "./photos";

// Still frames and a low-resolution clip of backed-up videos
// (docs/VIDEO-BACKUP.md). Both hang off the video's poster, the preview in
// photo_preview, and are removed with it by the foreign key.
export const videoRoutes = new Hono<AppContext>();

export const MAX_FRAMES_PER_VIDEO = 6;
export const MAX_CLIP_BYTES = 12_000_000;
/** All clips of one account together. */
export const MAX_CLIP_BYTES_PER_USER = 10_000_000_000;
// One second over the 60 s clients cut to: encoders round to whole frames.
const MAX_CLIP_DURATION_MS = 61_000;
const MAX_POSITION_MS = 7 * 24 * 60 * 60 * 1000;
export const CLIP_UPLOAD_PATH = /^\/api\/v1\/photos\/[^/]+\/[a-f0-9]{64}\/clip\/[a-f0-9]{64}$/;

export type VideoFrame = { positionMs: number; digest: string };
export type VideoMedia = {
  poster: string;
  frames: VideoFrame[];
  clip: { digest: string; sizeBytes: number; durationMs: number } | null;
};

/** SQL: the poster is listed and its record is live. ?1 user, ?2 record, ?3 poster. */
const POSTER_LISTED = `EXISTS (SELECT 1 FROM photo_preview AS p JOIN life_event AS e ON e.user_id = p.user_id AND e.id = p.event_id
  WHERE p.user_id = ?1 AND p.event_id = ?2 AND p.digest = ?3 AND e.source = 'photo' AND e.deleted_at IS NULL)`;
/** SQL: the cleanup job is removing objects at this key. ?1 user, ?2 record, ?4 key. */
const CLEANUP_LOCKED = `EXISTS (SELECT 1 FROM photo_cleanup_lock WHERE locked_until > ${DB_NOW_MS}
  AND prefix IN (?1 || '/', ?1 || '/' || ?2 || '/', ?4))`;

/** The frames and clips of a record the caller has checked, by poster. */
export async function listVideoMedia(db: D1Database, userId: string, eventId: string): Promise<VideoMedia[]> {
  const [frames, clips] = await db.batch<Record<string, unknown>>([
    db.prepare("SELECT poster, position_ms, digest FROM video_frame WHERE user_id = ?1 AND event_id = ?2 ORDER BY poster, position_ms")
      .bind(userId, eventId),
    db.prepare("SELECT poster, digest, size_bytes, duration_ms FROM video_clip WHERE user_id = ?1 AND event_id = ?2")
      .bind(userId, eventId),
  ]);
  const videos = new Map<string, VideoMedia>();
  const video = (poster: string) => {
    let entry = videos.get(poster);
    if (!entry) videos.set(poster, entry = { poster, frames: [], clip: null });
    return entry;
  };
  for (const row of frames?.results ?? []) {
    video(String(row.poster)).frames.push({ positionMs: Number(row.position_ms), digest: String(row.digest) });
  }
  for (const row of clips?.results ?? []) {
    video(String(row.poster)).clip = { digest: String(row.digest), sizeBytes: Number(row.size_bytes), durationMs: Number(row.duration_ms) };
  }
  return [...videos.values()].sort((first, second) => (first.poster < second.poster ? -1 : 1));
}

async function posterListed(c: Context<AppContext>, eventId: string, poster: string): Promise<boolean> {
  if (!idPattern.test(eventId) || !digestPattern.test(poster)) return false;
  const row = await c.env.DB.prepare(`SELECT ${POSTER_LISTED} AS listed`).bind(c.get("user").id, eventId, poster).first<{ listed: number }>();
  return row?.listed === 1;
}

type Upload = {
  eventId: string;
  poster: string;
  key: string;
  /** Records the stored object unless something is there already. ?1 user, ?2 record, ?3 poster, ?4 key, then `values`. */
  insert: string;
  values: Array<string | number>;
  /** SQL: this very object is recorded. Same parameters. */
  recorded: string;
  /** SQL: something is recorded in its place. It may only use the first `takenValues` of `values`. */
  taken: string;
  takenValues: number;
};

/**
 * Records an object just stored in R2, or queues it for the cleanup job when
 * it was not: the limits, the poster and the cleanup lock are checked in the
 * inserting statement, as for previews (lib/photos.ts).
 */
async function recordUpload(c: Context<AppContext>, upload: Upload, uploadedAt: number): Promise<"stored" | "missing" | "locked" | "full"> {
  const { eventId, poster, key, insert, values, recorded, taken, takenValues } = upload;
  const parameters = [c.get("user").id, eventId, poster, key, ...values];
  const time = `?${parameters.length + 1}`;
  await c.env.DB.batch([
    c.env.DB.prepare(`${insert} AND ${POSTER_LISTED} AND NOT ${CLEANUP_LOCKED} ON CONFLICT DO NOTHING`).bind(...parameters),
    c.env.DB.prepare(
      `INSERT INTO photo_cleanup (prefix, before_ms) SELECT ?4, ${time} WHERE NOT ${recorded}
       ON CONFLICT(prefix) DO UPDATE SET before_ms = MAX(photo_cleanup.before_ms, excluded.before_ms), start_after = NULL`,
    ).bind(...parameters, uploadedAt + 1),
  ]);
  const state = await c.env.DB.prepare(
    `SELECT ${taken} AS taken, ${POSTER_LISTED} AS listed, ${CLEANUP_LOCKED} AS locked`,
    // SQLite refuses more values than the statement has parameters.
  ).bind(...parameters.slice(0, 4 + takenValues)).first<{ taken: number; listed: number; locked: number }>();
  if (state?.taken) return "stored";
  if (!state?.listed) return "missing";
  return state.locked ? "locked" : "full";
}

const cleanupRunning = (c: Context<AppContext>) => c.json(
  { error: { code: "cleanup_running", message: "Older files of this record are being removed. Try again." } },
  503,
  { "Retry-After": String(CLEANUP_LOCK_MS / 1000) },
);

videoRoutes.get("/photos/:eventId/videos", async (c) => {
  const eventId = c.req.param("eventId");
  const userId = c.get("user").id;
  const live = idPattern.test(eventId) && await c.env.DB.prepare(
    "SELECT 1 FROM life_event WHERE user_id = ?1 AND id = ?2 AND source = 'photo' AND deleted_at IS NULL",
  ).bind(userId, eventId).first();
  if (!live) return c.json({ error: { code: "not_found" } }, 404);
  return c.json({ data: await listVideoMedia(c.env.DB, userId, eventId) });
});

videoRoutes.put("/photos/:eventId/:poster/frames/:positionMs/:digest", async (c) => {
  const { eventId, poster, digest } = c.req.param();
  const positionMs = /^\d{1,9}$/.test(c.req.param("positionMs")) ? Number(c.req.param("positionMs")) : NaN;
  if (!digestPattern.test(digest)) return c.json({ error: { code: "invalid_digest" } }, 400);
  if (!(positionMs <= MAX_POSITION_MS)) return c.json({ error: { code: "invalid_position" } }, 400);
  if (!await posterListed(c, eventId, poster)) return c.json({ error: { code: "not_found" } }, 404);
  const bytes = await readJpegBody(c, digest);
  if (bytes instanceof Response) return bytes;
  const userId = c.get("user").id;
  const { results: frames } = await c.env.DB.prepare(
    "SELECT position_ms FROM video_frame WHERE user_id = ?1 AND event_id = ?2 AND poster = ?3",
  ).bind(userId, eventId, poster).all<{ position_ms: number }>();
  // The first frame received for a position stays.
  if (frames.some((frame) => frame.position_ms === positionMs)) return c.body(null, 204);
  const full = () => c.json({ error: { code: "frame_limit", message: `A video can have at most ${MAX_FRAMES_PER_VIDEO} frames` } }, 409);
  if (frames.length >= MAX_FRAMES_PER_VIDEO) return full();

  const key = frameKey(userId, eventId, poster, positionMs, digest);
  const object = await c.env.PHOTO_PREVIEWS.put(key, bytes, { httpMetadata: { contentType: "image/jpeg" } });
  const atPosition = "SELECT 1 FROM video_frame WHERE user_id = ?1 AND event_id = ?2 AND poster = ?3 AND position_ms = ?5";
  const result = await recordUpload(c, {
    eventId,
    poster,
    key,
    insert: `INSERT INTO video_frame (user_id, event_id, poster, position_ms, digest) SELECT ?1, ?2, ?3, ?5, ?6
      WHERE (SELECT COUNT(*) FROM video_frame WHERE user_id = ?1 AND event_id = ?2 AND poster = ?3) < ${MAX_FRAMES_PER_VIDEO}`,
    values: [positionMs, digest],
    recorded: `EXISTS (${atPosition} AND digest = ?6)`,
    taken: `EXISTS (${atPosition})`,
    takenValues: 1,
  }, object.uploaded.getTime());
  if (result === "stored") return c.body(null, 204);
  if (result === "missing") return c.json({ error: { code: "not_found" } }, 404);
  return result === "locked" ? cleanupRunning(c) : full();
});

videoRoutes.get("/photos/:eventId/:poster/frames/:positionMs/:digest", async (c) => {
  const { eventId, poster, positionMs, digest } = c.req.param();
  const userId = c.get("user").id;
  const listed = await posterListed(c, eventId, poster) && await c.env.DB.prepare(
    "SELECT 1 FROM video_frame WHERE user_id = ?1 AND event_id = ?2 AND poster = ?3 AND position_ms = ?4 AND digest = ?5",
  ).bind(userId, eventId, poster, Number(positionMs), digest).first();
  const object = listed ? await c.env.PHOTO_PREVIEWS.get(frameKey(userId, eventId, poster, Number(positionMs), digest)) : null;
  if (!object) return c.json({ error: { code: "not_found" } }, 404);
  return new Response(object.body, { headers: IMAGE_HEADERS });
});

videoRoutes.put("/photos/:eventId/:poster/clip/:digest", async (c) => {
  const { eventId, poster, digest } = c.req.param();
  if (!digestPattern.test(digest)) return c.json({ error: { code: "invalid_digest" } }, 400);
  const durationMs = Number(c.req.query("durationMs"));
  if (!Number.isInteger(durationMs) || durationMs < 1 || durationMs > MAX_CLIP_DURATION_MS) {
    return c.json({ error: { code: "invalid_duration" } }, 400);
  }
  if (c.req.header("content-type")?.split(";")[0] !== "video/mp4") return c.json({ error: { code: "invalid_type" } }, 415);
  const size = Number(c.req.header("content-length") ?? NaN);
  if (!Number.isInteger(size)) return c.json({ error: { code: "length_required" } }, 411);
  if (size > MAX_CLIP_BYTES) return c.json({ error: { code: "invalid_size" } }, 413);
  const body = c.req.raw.body;
  if (size < 1 || !body) return c.json({ error: { code: "invalid_video" } }, 400);
  if (!await posterListed(c, eventId, poster)) return c.json({ error: { code: "not_found" } }, 404);
  const userId = c.get("user").id;
  const usage = await c.env.DB.prepare(
    `SELECT EXISTS (SELECT 1 FROM video_clip WHERE user_id = ?1 AND event_id = ?2 AND poster = ?3) AS stored,
       (SELECT SUM(size_bytes) FROM video_clip WHERE user_id = ?1) AS total`,
  ).bind(userId, eventId, poster).first<{ stored: number; total: number | null }>();
  // The first clip received for a video stays.
  if (usage?.stored) return c.body(null, 204);
  const full = () => c.json({ error: { code: "storage_limit", message: "The video backup limit has been reached" } }, 507);
  if ((usage?.total ?? 0) + size > MAX_CLIP_BYTES_PER_USER) return full();

  const key = clipKey(userId, eventId, poster, digest);
  let object: R2Object;
  try {
    // Streamed, so a clip is never held in memory; R2 checks the digest and
    // stores nothing when it does not match.
    object = await c.env.PHOTO_PREVIEWS.put(key, body, { sha256: digest, httpMetadata: { contentType: "video/mp4" } });
  } catch (error) {
    if (error instanceof Error && /checksum|digest|sha-?256/i.test(error.message)) return c.json({ error: { code: "invalid_digest" } }, 400);
    throw error;
  }
  const ofVideo = "SELECT 1 FROM video_clip WHERE user_id = ?1 AND event_id = ?2 AND poster = ?3";
  const result = await recordUpload(c, {
    eventId,
    poster,
    key,
    insert: `INSERT INTO video_clip (user_id, event_id, poster, digest, size_bytes, duration_ms) SELECT ?1, ?2, ?3, ?5, ?6, ?7
      WHERE COALESCE((SELECT SUM(size_bytes) FROM video_clip WHERE user_id = ?1), 0) + ?6 <= ${MAX_CLIP_BYTES_PER_USER}`,
    values: [digest, object.size, durationMs],
    recorded: `EXISTS (${ofVideo} AND digest = ?5)`,
    taken: `EXISTS (${ofVideo})`,
    takenValues: 0,
  }, object.uploaded.getTime());
  if (result === "stored") return c.body(null, 204);
  if (result === "missing") return c.json({ error: { code: "not_found" } }, 404);
  return result === "locked" ? cleanupRunning(c) : full();
});

/** One byte range of a file, "all" without a usable header, or null when it lies outside the file. */
export function parseRange(header: string | undefined, size: number): { offset: number; length: number } | "all" | null {
  const match = /^bytes=(\d*)-(\d*)$/.exec(header?.trim() ?? "");
  if (!match || (!match[1] && !match[2])) return "all";
  if (!match[1]) {
    const length = Math.min(Number(match[2]), size);
    return length > 0 ? { offset: size - length, length } : null;
  }
  const offset = Number(match[1]);
  const end = match[2] ? Math.min(Number(match[2]), size - 1) : size - 1;
  if (match[2] && Number(match[2]) < offset) return "all";
  return offset < size ? { offset, length: end - offset + 1 } : null;
}

videoRoutes.get("/photos/:eventId/:poster/clip/:digest", async (c) => {
  const { eventId, poster, digest } = c.req.param();
  const userId = c.get("user").id;
  const clip = await posterListed(c, eventId, poster) ? await c.env.DB.prepare(
    "SELECT size_bytes FROM video_clip WHERE user_id = ?1 AND event_id = ?2 AND poster = ?3 AND digest = ?4",
  ).bind(userId, eventId, poster, digest).first<{ size_bytes: number }>() : null;
  if (!clip) return c.json({ error: { code: "not_found" } }, 404);
  const size = clip.size_bytes;
  // Safari only plays a video whose server answers byte ranges.
  const range = parseRange(c.req.header("range"), size);
  if (!range) return c.body(null, 416, { "Content-Range": `bytes */${size}` });
  const object = await c.env.PHOTO_PREVIEWS.get(clipKey(userId, eventId, poster, digest), range === "all" ? undefined : { range });
  if (!object) return c.json({ error: { code: "not_found" } }, 404);
  const headers = { ...IMAGE_HEADERS, "Content-Type": "video/mp4", "Accept-Ranges": "bytes" };
  if (range === "all") return new Response(object.body, { headers: { ...headers, "Content-Length": String(size) } });
  return new Response(object.body, { status: 206, headers: {
    ...headers,
    "Content-Length": String(range.length),
    "Content-Range": `bytes ${range.offset}-${range.offset + range.length - 1}/${size}`,
  } });
});
