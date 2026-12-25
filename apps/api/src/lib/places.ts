import { Hono } from "hono";
import type { AppContext } from "./auth";
import { advanceSequenceStatement, type BatchRejection, groupsOf, MAX_CLIENT_CLOCK_SKEW_MS, rejectedId, TOMBSTONE_RETENTION_MS } from "./life-events";

// Names the user gives to places they stay at ("Home", "Office"). A place is a
// name at one or more anchors (a coordinate and a radius); clients show the
// name for stays within an anchor's radius (docs/CORRECTIONS.md). There are few
// of them, so they are synced as a whole: a client reads the full list and
// sends the places it changed. Conflicts resolve as last-writer-wins on the
// client clock, like timeline records.
export const placeRoutes = new Hono<AppContext>();

export const MAX_PLACES = 2_000;
// Deleted places are kept so other devices learn of the deletion, and only the
// newest this many per account: with the live cap, GET /places then always
// returns every live place and every kept tombstone. An evicted tombstone is
// the oldest deletion, which a device that synced since has already applied.
export const MAX_PLACE_TOMBSTONES = 2_000;
const MAX_BATCH = 200;
// D1 allows 100 bound parameters per statement.
const ID_LOOKUP_SIZE = 90;
const PURGE_BATCH_SIZE = 1_000;
const PURGE_MAX_BATCHES = 20;
export const MAX_PLACE_NAME_LENGTH = 80;
const MAX_ID_LENGTH = 120;
export const MIN_PLACE_RADIUS_METERS = 25;
export const MAX_PLACE_RADIUS_METERS = 500;
export const DEFAULT_PLACE_RADIUS_METERS = 100;
export const MAX_PLACE_ANCHORS = 20;

export type PlaceAnchor = { latitude: number; longitude: number; radiusMeters: number };

/**
 * A place as clients send and receive it. `radiusMeters`, `anchors` and
 * `mergedInto` are undefined when a client did not send them (an older app);
 * the stored values are then kept.
 */
export type Place = {
  id: string;
  name: string;
  latitude: number;
  longitude: number;
  radiusMeters?: number;
  anchors?: PlaceAnchor[];
  mergedInto?: string;
  updatedAt: number;
  deleted: boolean;
};

const finite = (value: unknown): value is number => typeof value === "number" && Number.isFinite(value);

const isLatitude = (value: unknown): value is number => finite(value) && value >= -90 && value <= 90;
const isLongitude = (value: unknown): value is number => finite(value) && value >= -180 && value <= 180;

export function clampRadius(value: number): number {
  return Math.min(MAX_PLACE_RADIUS_METERS, Math.max(MIN_PLACE_RADIUS_METERS, Math.round(value)));
}

export function normalizeAnchors(value: unknown): PlaceAnchor[] | undefined {
  if (!Array.isArray(value)) return undefined;
  return value.slice(0, MAX_PLACE_ANCHORS).flatMap((item) => {
    if (typeof item !== "object" || item === null) return [];
    const raw = item as Record<string, unknown>;
    if (!isLatitude(raw.latitude) || !isLongitude(raw.longitude)) return [];
    const radius = finite(raw.radiusMeters) ? clampRadius(raw.radiusMeters) : DEFAULT_PLACE_RADIUS_METERS;
    return [{ latitude: raw.latitude, longitude: raw.longitude, radiusMeters: radius }];
  });
}

export function normalizePlace(input: unknown, now = Date.now()): { data?: Place; error?: string } {
  if (typeof input !== "object" || input === null) return { error: "must be an object" };
  const raw = input as Record<string, unknown>;
  const id = typeof raw.id === "string" ? raw.id.trim() : "";
  const deleted = raw.deleted === true;
  const name = typeof raw.name === "string" ? raw.name.trim().slice(0, MAX_PLACE_NAME_LENGTH) : "";
  if (!id || id.length > MAX_ID_LENGTH) return { error: `id must be 1-${MAX_ID_LENGTH} characters` };
  if (!finite(raw.updatedAt)) return { error: "updatedAt must be a number" };
  if (!isLatitude(raw.latitude) || !isLongitude(raw.longitude)) return { error: "latitude and longitude must be a valid coordinate" };
  if (!deleted && !name) return { error: "name is required" };
  const mergedInto = typeof raw.mergedInto === "string" ? raw.mergedInto.trim() : "";
  const anchors = normalizeAnchors(raw.anchors);
  return { data: {
    id,
    name,
    latitude: raw.latitude,
    longitude: raw.longitude,
    ...(finite(raw.radiusMeters) ? { radiusMeters: clampRadius(raw.radiusMeters) } : {}),
    ...(anchors ? { anchors } : {}),
    ...(deleted && mergedInto && mergedInto.length <= MAX_ID_LENGTH && mergedInto !== id ? { mergedInto } : {}),
    updatedAt: Math.min(Math.round(raw.updatedAt), now + MAX_CLIENT_CLOCK_SKEW_MS),
    deleted,
  } };
}

export const PLACE_COLUMNS = "id, name, latitude, longitude, radius_meters, anchors, merged_into, updated_at, deleted";

/** A stored row as clients receive it. A deleted place keeps only what last-writer-wins and merging need. */
export function placeFromRow(row: Record<string, unknown>): Place {
  const deleted = row.deleted === 1;
  let anchors: PlaceAnchor[] | undefined;
  if (!deleted && typeof row.anchors === "string") {
    try {
      anchors = normalizeAnchors(JSON.parse(row.anchors));
    } catch {
      anchors = undefined;
    }
  }
  return {
    id: String(row.id),
    name: deleted ? "" : String(row.name),
    latitude: Number(row.latitude),
    longitude: Number(row.longitude),
    ...(!deleted && finite(row.radius_meters) ? { radiusMeters: row.radius_meters } : {}),
    ...(anchors?.length ? { anchors } : {}),
    ...(deleted && typeof row.merged_into === "string" && row.merged_into ? { mergedInto: row.merged_into } : {}),
    updatedAt: Number(row.updated_at),
    deleted,
  };
}

export async function readPlaces(db: D1Database, userId: string): Promise<Place[]> {
  // Live places are bounded by the write-time limit and are never cut here.
  // Tombstones are bounded by eviction; reading only the newest still holds an
  // account written before the cap until its next deletion evicts the rest.
  const { results } = await db.prepare(
    `SELECT ${PLACE_COLUMNS} FROM place WHERE user_id = ?1 AND deleted = 0
     UNION ALL
     SELECT * FROM (SELECT ${PLACE_COLUMNS} FROM place WHERE user_id = ?1 AND deleted = 1 ORDER BY updated_at DESC, id LIMIT ?2)
     ORDER BY deleted, id`,
  ).bind(userId, MAX_PLACE_TOMBSTONES).all<Record<string, unknown>>();
  return results.map(placeFromRow);
}

export class PlaceLimitError extends Error {}
/** A place was changed or deleted since it was read; nothing was written. */
export class PlaceConflictError extends Error {}

// json() fails on the text "changed", which aborts the batch it runs in.
const requireUnchanged = (db: D1Database, userId: string, places: Place[]) => db.prepare(
  `SELECT json(CASE WHEN (
     SELECT COUNT(*) FROM json_each(?2) AS item JOIN place
       ON place.user_id = ?1 AND place.id = json_extract(item.value, '$[0]')
         AND place.updated_at = json_extract(item.value, '$[1]') AND place.deleted = 0
   ) = ?3 THEN '1' ELSE 'changed' END) AS unchanged`,
).bind(userId, JSON.stringify(places.map((place) => [place.id, place.updatedAt])), places.length);

/**
 * Writes places, each only when it is newer than the stored copy. Fields a
 * client did not send keep their stored value; deleting a place erases its
 * name, coordinate, radius and anchors.
 *
 * With `serverClock` (edits made on the server, the MCP tools) every write
 * applies and takes an updated_at above the stored one, decided in the same
 * statement, so an edit wins over a device whose clock runs ahead. `basis`
 * holds the places the edit was computed from, as they were read: when one of
 * them changed meanwhile nothing is written and PlaceConflictError is thrown.
 */
export async function writePlaces(db: D1Database, userId: string, places: Place[], { serverClock = false, basis = [] }: { serverClock?: boolean; basis?: Place[] } = {}): Promise<void> {
  if (!places.length) return;
  // Capacity follows what the statements below will actually do. Updating a
  // live place and writing a tombstone take no slot; a new place or one that
  // comes back from a tombstone takes one, and deleting a live place in the
  // same batch gives one back. A write older than the stored row changes
  // nothing, so it takes and frees nothing either.
  const ids = [...new Set(places.map((place) => place.id))];
  const stored = new Map<string, { deleted: boolean; updatedAt: number }>();
  for (const group of groupsOf(ids, ID_LOOKUP_SIZE)) {
    const { results } = await db.prepare(
      `SELECT id, deleted, updated_at FROM place
       WHERE user_id = ?1 AND id IN (${group.map((_, index) => `?${index + 2}`).join(", ")})`,
    ).bind(userId, ...group).all<{ id: string; deleted: number; updated_at: number }>();
    results.forEach((row) => stored.set(row.id, { deleted: row.deleted === 1, updatedAt: Number(row.updated_at) }));
  }
  // A batch can name an id twice; only its final state takes capacity. The
  // SQL uses a strict `>` against the stored row, so the first write wins a
  // timestamp tie.
  const effective = new Map<string, Place>();
  for (const place of places) {
    const previous = effective.get(place.id);
    if (!previous || serverClock || place.updatedAt > previous.updatedAt) effective.set(place.id, place);
  }
  const added = new Set<string>();
  const freed = new Set<string>();
  for (const place of effective.values()) {
    const current = stored.get(place.id);
    if (!current) {
      if (!place.deleted) added.add(place.id);
      continue;
    }
    if (!serverClock && place.updatedAt <= current.updatedAt) continue;
    if (place.deleted) {
      if (!current.deleted) freed.add(place.id);
    } else if (current.deleted) {
      added.add(place.id);
    }
  }
  if (added.size > 0) {
    const live = await db.prepare("SELECT COUNT(*) AS count FROM place WHERE user_id = ?1 AND deleted = 0")
      .bind(userId).first<{ count: number }>();
    if ((live?.count ?? 0) - freed.size + added.size > MAX_PLACES) throw new PlaceLimitError("The place limit has been reached");
  }
  const statements = [
    ...(basis.length ? [requireUnchanged(db, userId, basis)] : []),
    // Places have no updated_at from the sequence (the client clock decides
    // last-writer-wins), but a write still moves the sync cursor so other
    // devices notice that they have to read the list again.
    advanceSequenceStatement(db, userId, places.length, 0),
    ...places.map((place) => db.prepare(
      `INSERT INTO place (user_id, id, name, latitude, longitude, radius_meters, anchors, merged_into, updated_at, deleted)
       VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
       ON CONFLICT(user_id, id) DO UPDATE SET
         name = excluded.name, latitude = excluded.latitude, longitude = excluded.longitude,
         radius_meters = CASE WHEN excluded.deleted = 1 THEN NULL ELSE COALESCE(excluded.radius_meters, place.radius_meters) END,
         anchors = CASE WHEN excluded.deleted = 1 THEN NULL ELSE COALESCE(excluded.anchors, place.anchors) END,
         merged_into = excluded.merged_into,
         updated_at = ${serverClock ? "MAX(place.updated_at + 1, excluded.updated_at)" : "excluded.updated_at"},
         deleted = excluded.deleted
       WHERE ${serverClock ? "1" : "excluded.updated_at > place.updated_at"}`,
    ).bind(
      userId,
      place.id,
      place.deleted ? "" : place.name,
      // The coordinate of a deleted place is erased with its name.
      place.deleted ? 0 : place.latitude,
      place.deleted ? 0 : place.longitude,
      place.deleted ? null : place.radiusMeters ?? null,
      place.deleted || !place.anchors ? null : JSON.stringify(place.anchors),
      place.deleted ? place.mergedInto ?? null : null,
      place.updatedAt,
      place.deleted ? 1 : 0,
    )),
    ...(places.some((place) => place.deleted) ? [db.prepare(
      `DELETE FROM place WHERE user_id = ?1 AND deleted = 1 AND id IN (
         SELECT id FROM place WHERE user_id = ?1 AND deleted = 1 ORDER BY updated_at DESC, id LIMIT -1 OFFSET ?2
       )`,
    ).bind(userId, MAX_PLACE_TOMBSTONES)] : []),
  ];
  try {
    await db.batch(statements);
  } catch (error) {
    if (basis.length && error instanceof Error && error.message.includes("malformed JSON")) {
      throw new PlaceConflictError("The place was changed meanwhile");
    }
    throw error;
  }
}

// A deleted place only has to stay until every device had a chance to read the
// list again; then it is removed. Returns the number of rows removed.
export async function purgeDeletedPlaces(db: D1Database, now: number): Promise<number> {
  const cutoff = now - TOMBSTONE_RETENTION_MS;
  let purged = 0;
  for (let batch = 0; batch < PURGE_MAX_BATCHES; batch += 1) {
    const result = await db.prepare(
      `DELETE FROM place
       WHERE (user_id, id) IN (
         SELECT user_id, id FROM place WHERE deleted = 1 AND updated_at < ?1 LIMIT ?2
       )`,
    ).bind(cutoff, PURGE_BATCH_SIZE).run();
    purged += result.meta.changes;
    if (result.meta.changes < PURGE_BATCH_SIZE) break;
  }
  return purged;
}

placeRoutes.get("/places", async (c) => {
  const response = c.json({ data: await readPlaces(c.env.DB, c.get("user").id) });
  response.headers.set("Cache-Control", "no-store");
  return response;
});

placeRoutes.put("/places", async (c) => {
  const body = await c.req.json<{ places?: unknown }>().catch(() => null);
  const raw = body?.places;
  if (!Array.isArray(raw) || raw.length === 0 || raw.length > MAX_BATCH) {
    return c.json({ error: { code: "invalid_places", message: `places must contain 1-${MAX_BATCH} items` } }, 400);
  }
  const now = Date.now();
  // Invalid items are reported, like /events/batch does, so a client can stop
  // resending them; the valid ones are still written.
  const places: Place[] = [];
  const rejected: BatchRejection[] = [];
  raw.forEach((item, index) => {
    const parsed = normalizePlace(item, now);
    if (parsed.data) places.push(parsed.data);
    else rejected.push({ kind: "place", index, id: rejectedId(item), message: parsed.error ?? "invalid" });
  });
  if (places.length) {
    try {
      await writePlaces(c.env.DB, c.get("user").id, places);
    } catch (error) {
      if (error instanceof PlaceLimitError) {
        return c.json({ error: { code: "storage_limit", message: error.message } }, 507);
      }
      throw error;
    }
  }
  return c.json({ data: { accepted: places.length, ...(rejected.length ? { rejected } : {}) } });
});
