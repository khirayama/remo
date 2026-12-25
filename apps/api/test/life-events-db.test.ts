/// <reference types="node" />
import { DatabaseSync } from "node:sqlite";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { noStoreCache } from "../src/index";
import type { AppContext } from "../src/lib/auth";
import { lifeEventRoutes, MAX_BATCH_ITEMS, MAX_CHUNK_BYTES, MAX_CLIENT_CLOCK_SKEW_MS, MAX_PHOTO_EVENTS_PER_USER, TOMBSTONE_RETENTION_MS } from "../src/lib/life-events";
import { placeRoutes, MAX_PLACES, MAX_PLACE_TOMBSTONES, PlaceConflictError, writePlaces } from "../src/lib/places";
import { runMaintenance } from "../src/lib/maintenance";
import { CLEANUP_LOCK_MS, MAX_PREVIEWS_PER_USER, photoRoutes, purgePhotoCleanup, UNRECORDED_GRACE_MS } from "../src/lib/photos";
import { d1, migrate } from "./support/sqlite-d1";

function setup(onStatement?: (sql: string) => void) {
  const database = new DatabaseSync(":memory:");
  migrate(database, "", "9999");
  database.exec("PRAGMA foreign_keys = ON");
  database.exec(`INSERT INTO "user" (id, name, email, created_at, updated_at)
    VALUES ('user-1', 'One', 'one@example.com', 0, 0), ('user-2', 'Two', 'two@example.com', 0, 0)`);
  const env = { DB: d1(database, onStatement) };
  const as = (userId: string) => {
    const app = new Hono<AppContext>();
    app.use("*", async (c, next) => {
      c.set("user", { id: userId, email: `${userId}@example.com`, name: userId });
      await next();
    });
    app.route("/", lifeEventRoutes);
    app.route("/", placeRoutes);
    const json = async (path: string, method: string, body?: unknown) => {
      const response = await app.request(path, {
        method,
        ...(body === undefined ? {} : { headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }),
      }, env);
      return { status: response.status, body: await response.json() as any };
    };
    return {
      get: (path: string) => json(path, "GET"),
      batch: (body: unknown) => json("/events/batch", "POST", body),
      putPlaces: (places: unknown) => json("/places", "PUT", { places }),
      deleteAll: async () => (await app.request("/data", { method: "DELETE" }, env)).status,
      /** Follows a sync to its end and returns everything it delivered. */
      sync: async (cursor?: string) => {
        const ids: string[] = [];
        const deletedIds: string[] = [];
        const deletions: Array<{ id: string; deletedAt: number }> = [];
        let path = cursor ? `/events?cursor=${encodeURIComponent(cursor)}` : "/events";
        let pages = 0;
        for (;;) {
          const { body } = await json(path, "GET");
          pages += 1;
          ids.push(...body.data.map((row: { id: string }) => row.id));
          deletedIds.push(...body.meta.deletedIds);
          deletions.push(...body.meta.deletions);
          if (body.meta.nextPage) path = `/events?page=${encodeURIComponent(body.meta.nextPage)}`;
          else if (body.meta.nextCursorToken) path = `/events?cursor=${encodeURIComponent(body.meta.nextCursorToken)}`;
          else return { ids, deletedIds, deletions, cursor: body.meta.cursor as string | null, pages, full: body.meta.full as boolean };
        }
      },
    };
  };
  return { database, as, env };
}

const HOUR = 60 * 60 * 1000;
const T0 = Date.UTC(2026, 8, 1);

/** An in-memory R2 bucket: keys with their upload time, listed in key order. */
function fakeBucket() {
  const objects = new Map<string, number>();
  const state = { clock: Date.now(), failDeletes: false, onPut: () => {} };
  const bucket = {
    put: async (key: string) => {
      state.onPut();
      objects.set(key, state.clock);
      return { key, uploaded: new Date(state.clock) };
    },
    delete: async (keys: string | string[]) => {
      if (state.failDeletes) throw new Error("R2 unavailable");
      [keys].flat().forEach((key) => objects.delete(key));
    },
    list: async ({ prefix = "", limit = 1000, cursor, startAfter }: R2ListOptions) => {
      const after = cursor ?? startAfter;
      const keys = [...objects.keys()].filter((key) => key.startsWith(prefix) && (!after || key > after)).sort();
      const page = keys.slice(0, limit);
      const truncated = keys.length > limit;
      return { objects: page.map((key) => ({ key, uploaded: new Date(objects.get(key)!) })), truncated, ...(truncated ? { cursor: page.at(-1) } : {}) };
    },
  } as unknown as R2Bucket;
  return { objects, state, bucket };
}

const jpeg = async (byte: number) => {
  const bytes = new Uint8Array([0xff, 0xd8, 0xff, byte]);
  const digest = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)), (value) => value.toString(16).padStart(2, "0")).join("");
  return { bytes, digest };
};

function photoApp(env: { DB: D1Database }, bucket: R2Bucket) {
  const app = new Hono<AppContext>();
  app.use("*", async (c, next) => {
    c.set("user", { id: "user-1", email: "user-1@example.com", name: "user-1" });
    await next();
  });
  app.route("/", photoRoutes);
  const bindings = { ...env, PHOTO_PREVIEWS: bucket };
  return {
    upload: async (byte: number) => {
      const { bytes, digest } = await jpeg(byte);
      const response = await app.request(`/photos/pic/${digest}`, { method: "PUT", headers: { "Content-Type": "image/jpeg" }, body: bytes }, bindings);
      return { status: response.status, digest };
    },
    manifest: async (digests: string[]) => (await app.request("/photos/pic", {
      method: "PUT", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ digests }),
    }, bindings)).json() as Promise<any>,
    image: async (digest: string) => (await app.request(`/photos/pic/${digest}`, {}, bindings)).status,
    list: async () => ((await (await app.request("/photos/pic", {}, bindings)).json()) as any).data as string[],
  };
}

const event = (id: string, updatedAt: number, extra: Record<string, unknown> = {}) => ({
  id,
  startedAt: T0,
  latitude: 35.6,
  longitude: 139.7,
  source: "location",
  updatedAt,
  ...extra,
});
const photo = (id: string, updatedAt: number, extra: Record<string, unknown> = {}) => event(id, updatedAt, { source: "photo", ...extra });

describe("timeline sync against SQLite", () => {
  it("stores location samples in one row per time window", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    const result = await user.batch({ events: [
      event("a", 10), event("b", 10, { startedAt: T0 + HOUR }), event("c", 10, { startedAt: T0 + 7 * HOUR }),
    ] });
    expect(result.body.data).toEqual({ accepted: 3, changed: 3, deleted: 0 });

    expect(database.prepare("SELECT sample_count FROM location_chunk ORDER BY bucket").all()).toEqual([{ sample_count: 2 }, { sample_count: 1 }]);
    expect(database.prepare("SELECT event_id FROM location_sample_index ORDER BY event_id").all()).toEqual([
      { event_id: "a" }, { event_id: "b" }, { event_id: "c" },
    ]);
    expect(database.prepare("SELECT COUNT(*) AS count FROM life_event").get()).toEqual({ count: 0 });
    expect(database.prepare("SELECT chunk_count FROM user_sync_state").get()).toEqual({ chunk_count: 2 });
    expect((await user.sync()).ids.sort()).toEqual(["a", "b", "c"]);
  });

  it("applies last-writer-wins and skips identical rewrites", async () => {
    const { as } = setup();
    const user = as("user-1");

    for (const make of [event, photo]) {
      const id = make === event ? "loc" : "pic";
      expect((await user.batch({ events: [make(id, 10)] })).body.data).toEqual({ accepted: 1, changed: 1, deleted: 0 });
      expect((await user.batch({ events: [make(id, 10)] })).body.data.changed).toBe(0);
      expect((await user.batch({ events: [make(id, 5, { latitude: 1, longitude: 1 })] })).body.data.changed).toBe(0);
      expect((await user.batch({ events: [make(id, 20, { latitude: 36 })] })).body.data.changed).toBe(1);
    }

    const synced = await user.get("/events");
    expect(synced.body.data).toMatchObject([
      { id: "pic", source: "photo", latitude: 36, updatedAt: 20 },
      { id: "loc", source: "location", latitude: 36, updatedAt: 20 },
    ]);
  });

  it("round-trips the device clock time of a location sample through its chunk", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    // The SQLite shim binds the sequence offset as a REAL, so a fresh sequence value reads "123.0".
    const payload = () => (database.prepare("SELECT payload FROM location_chunk").get() as { payload: string }).payload.replace(/\.0(?=[,\]])/g, "");
    const seq = () => (database.prepare("SELECT updated_at FROM location_chunk").get() as { updated_at: number }).updated_at;
    const deviceStartedAt = T0 - 3 * HOUR;
    const plain = (writtenAt: number) => `["plain",${T0},35.6,139.7,null,10,${writtenAt}]`;

    await user.batch({ events: [event("plain", 10)] });
    const plainSeq = seq();
    expect(payload()).toBe(`[${plain(plainSeq)}]`);

    await user.batch({ events: [event("moved", 10, { deviceStartedAt })] });
    const movedSeq = seq();
    const stored = `[${plain(plainSeq)},["moved",${T0},35.6,139.7,null,10,${movedSeq},${deviceStartedAt}]]`;
    expect(payload()).toBe(stored);

    // An identical resend changes nothing, and rewriting the window keeps the value.
    expect((await user.batch({ events: [event("moved", 10, { deviceStartedAt })] })).body.data.changed).toBe(0);
    await user.batch({ events: [event("other", 10)] });
    expect(payload()).toContain(`,${movedSeq},${deviceStartedAt}]`);

    const full = (await user.get("/events")).body.data as Array<Record<string, unknown>>;
    expect(full.find((item) => item.id === "moved")).toMatchObject({ startedAt: T0, deviceStartedAt });
    expect(full.find((item) => item.id === "plain")).not.toHaveProperty("deviceStartedAt");
    const incremental = (await user.get(`/events?cursor=${encodeURIComponent(`${plainSeq}|~`)}`)).body.data as Array<Record<string, unknown>>;
    expect(incremental.find((item) => item.id === "moved")).toMatchObject({ deviceStartedAt });

    // At the same updatedAt, a different device time is a different record.
    expect((await user.batch({ events: [event("moved", 10, { deviceStartedAt: deviceStartedAt + HOUR })] })).body.data.changed).toBe(1);
    expect((await user.batch({ events: [event("moved", 10)] })).body.data.changed).toBe(1);
    expect(payload()).not.toContain(String(deviceStartedAt + HOUR));
  });

  it("does not write when a batch changes nothing", async () => {
    const statements: string[] = [];
    const { as } = setup((sql) => statements.push(sql));
    const user = as("user-1");
    await user.batch({ events: [event("a", 10)] });
    statements.length = 0;
    await user.batch({ events: [event("a", 10)] });
    expect(statements.filter((sql) => !/^\s*SELECT/i.test(sql))).toEqual([]);
  });

  it("keeps the auto-placement flag when a client omits it", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("p", 10, { photoLocationAutoPlacementDisabled: true })] });
    await user.batch({ events: [photo("p", 20, { photoLocationAutoPlacementDisabled: null })] });

    expect((await user.get("/events")).body.data[0].photoLocationAutoPlacementDisabled).toBe(true);
  });

  it("scopes client ids per user", async () => {
    const { as } = setup();
    for (const make of [event, photo]) {
      const id = make === event ? "shared" : "shared-photo";
      await as("user-1").batch({ events: [make(id, 10)] });
      expect((await as("user-2").batch({ events: [make(id, 5)] })).body.data.changed).toBe(1);
    }
    expect((await as("user-1").get("/events")).body.data.map((row: any) => row.updatedAt)).toEqual([10, 10]);
    expect((await as("user-2").get("/events")).body.data.map((row: any) => row.updatedAt)).toEqual([5, 5]);
  });

  it("deletes photo records and location samples using the client clock", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("old", 10), photo("newer", 30), event("loc-old", 10), event("loc-newer", 30)] });

    const result = await user.batch({ deletions: [
      { id: "old", deletedAt: 20 }, { id: "newer", deletedAt: 20 },
      { id: "loc-old", deletedAt: 20 }, { id: "loc-newer", deletedAt: 20 }, { id: "missing" },
    ] });
    expect(result.body.data).toEqual({ accepted: 0, changed: 0, deleted: 2 });

    const synced = await user.sync();
    expect(synced.ids.sort()).toEqual(["loc-newer", "newer"]);
    expect(synced.deletedIds.sort()).toEqual(["loc-old", "old"]);
    // Records deleted one by one are removed from other devices too.
    expect(synced.deletions.sort((a, b) => a.id.localeCompare(b.id))).toEqual([{ id: "loc-old", deletedAt: 20 }, { id: "old", deletedAt: 20 }]);

    // An edit made after the deletion restores the record; a stale one does not.
    expect((await user.batch({ events: [photo("old", 15)] })).body.data.changed).toBe(0);
    expect((await user.batch({ events: [photo("old", 25)] })).body.data.changed).toBe(1);
    expect((await user.sync()).deletions.map((item) => item.id)).toEqual(["loc-old"]);
  });

  it("keeps a deleted location sample deleted across a stale upload and revives it on a newer one", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("loc", 10)] });
    await user.batch({ deletions: [{ id: "loc", deletedAt: 20, startedAt: T0, source: "location" }] });

    // A device that was offline re-uploads the old copy: the deletion wins.
    expect((await user.batch({ events: [event("loc", 15)] })).body.data.changed).toBe(0);
    expect((await user.sync()).ids).toEqual([]);

    // A newer edit does revive the sample, and the tombstone must go with it.
    expect((await user.batch({ events: [event("loc", 25)] })).body.data.changed).toBe(1);
    const revived = await user.sync();
    expect(revived.ids).toEqual(["loc"]);
    expect(revived.deletions).toEqual([]);

    // It is an ordinary sample again, so a deletion without a hint finds it.
    expect((await user.batch({ deletions: [{ id: "loc", deletedAt: 30 }] })).body.data.deleted).toBe(1);
    expect((await user.sync()).deletedIds).toEqual(["loc"]);
  });

  it("finds a location sample to delete from the hints or the sample index", async () => {
    const statements: string[] = [];
    const { as } = setup((sql) => statements.push(sql));
    const user = as("user-1");
    await user.batch({ events: [event("hinted", 10), event("searched", 10, { startedAt: T0 + 30 * HOUR })] });

    statements.length = 0;
    expect((await user.batch({ deletions: [{ id: "hinted", deletedAt: 20, startedAt: T0, source: "location" }] })).body.data.deleted).toBe(1);
    expect(statements.some((sql) => sql.includes("instr("))).toBe(false);

    statements.length = 0;
    expect((await user.batch({ deletions: [{ id: "searched", deletedAt: 20 }] })).body.data.deleted).toBe(1);
    expect(statements.some((sql) => sql.includes("location_sample_index"))).toBe(true);
    expect(statements.some((sql) => sql.includes("instr("))).toBe(false);
    expect((await user.sync()).ids).toEqual([]);
    // A photo hint never searches the chunks.
    statements.length = 0;
    await user.batch({ deletions: [{ id: "unknown-photo", deletedAt: 20, source: "photo" }] });
    expect(statements.some((sql) => sql.includes("location_chunk"))).toBe(false);
  });

  it("returns only what changed after the incremental cursor", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("a", 10), photo("p", 10)] });
    const first = await user.sync();
    expect(first.full).toBe(true);
    const cursor = first.cursor!;
    expect((await user.get("/events/head")).body.data.cursor).toBe(cursor);

    const unchanged = await user.get(`/events?cursor=${encodeURIComponent(cursor)}`);
    expect(unchanged.body).toMatchObject({ data: [], meta: { cursor, full: false, hasMore: false } });

    // "b" joins the chunk that already holds "a"; only "b" is sent.
    await user.batch({ events: [event("b", 10, { startedAt: T0 + 1 }), photo("q", 10)] });
    const head = await user.get("/events/head");
    const changed = await user.sync(cursor);
    expect(changed.ids.sort()).toEqual(["b", "q"]);
    expect(changed.cursor).toBe(head.body.data.cursor);
    expect((await user.sync(changed.cursor!)).ids).toEqual([]);
  });

  it("moves the cursor past writes that changed nothing", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("p", 10)] });
    const cursor = (await user.sync()).cursor!;
    // A stale edit takes a sequence value but leaves the row alone.
    await user.batch({ events: [photo("p", 5, { photoCount: 9 })] });
    const head = (await user.get("/events/head")).body.data.cursor as string;
    expect(head).not.toBe(cursor);
    expect((await user.sync(cursor)).cursor).toBe(head);
  });

  it("applies valid items and reports invalid ones instead of failing the batch", async () => {
    const { as } = setup();
    const user = as("user-1");
    const result = await user.batch({
      events: [event("x".repeat(121), 10), null, event("ok", 10)],
      deletions: [{ id: "" }],
    });
    expect(result.status).toBe(200);
    expect(result.body.data).toMatchObject({ accepted: 1, changed: 1, deleted: 0 });
    expect(result.body.data.rejected.map((item: { kind: string; index: number }) => [item.kind, item.index]))
      .toEqual([["event", 0], ["event", 1], ["deletion", 0]]);
    expect((await user.get("/events")).body.data.map((row: { id: string }) => row.id)).toEqual(["ok"]);

    expect((await user.batch({ events: [], deletions: [] })).status).toBe(400);
    expect((await user.batch({ events: "x" })).status).toBe(400);
    expect((await user.batch({ events: Array.from({ length: MAX_BATCH_ITEMS + 1 }, (_, index) => event(`e${index}`, 10)) })).status).toBe(400);
  });

  it("caps client timestamps that run ahead of the server clock", async () => {
    const { as } = setup();
    const user = as("user-1");
    const farFuture = Date.now() + 365 * 24 * 60 * 60 * 1000;
    await user.batch({ events: [photo("skewed", farFuture)] });
    const stored = (await user.get("/events")).body.data[0].updatedAt as number;
    expect(stored).toBeLessThanOrEqual(Date.now() + MAX_CLIENT_CLOCK_SKEW_MS);
    // A correct device editing later still wins.
    expect((await user.batch({ events: [photo("skewed", Date.now() + MAX_CLIENT_CLOCK_SKEW_MS + 1_000, { photoCount: 2 })] })).body.data.changed).toBe(1);
  });

  it("queues preview cleanup only for deleted photo records", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("loc", 10), photo("pic", 10)] });
    database.exec("INSERT INTO photo_preview (user_id, event_id, digest) VALUES ('user-1', 'pic', 'd1')");
    database.exec("UPDATE user_sync_state SET preview_count = 1 WHERE user_id = 'user-1'");
    const result = await user.batch({ deletions: [{ id: "loc", deletedAt: 20 }, { id: "pic", deletedAt: 20 }] });
    expect(result.body.data.deleted).toBe(2);
    expect(database.prepare("SELECT prefix FROM photo_cleanup").all()).toEqual([{ prefix: "user-1/pic/" }]);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_preview").get()).toEqual({ count: 0 });
    expect(database.prepare("SELECT preview_count FROM user_sync_state").get()).toEqual({ preview_count: 0 });
  });

  it("gives every written row its own increasing sequence value", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("b", 10)] });
    // Simulate a clock step backwards: the sequence is ahead of wall time.
    const future = Date.now() + 60_000;
    database.exec(`UPDATE user_sync_state SET seq = ${future}`);
    database.exec(`UPDATE life_event SET updated_at = ${future} WHERE id = 'b'`);
    const cursor = (await user.sync()).cursor!;

    // "a" sorts before "b"; with wall time alone it would land behind the cursor.
    await user.batch({ events: [photo("a", 10), photo("c", 10), event("loc", 10)] });
    expect((await user.sync(cursor)).ids).toEqual(["a", "c", "loc"]);

    const rows = database.prepare(
      "SELECT id, updated_at FROM life_event UNION ALL SELECT 'chunk', updated_at FROM location_chunk ORDER BY updated_at",
    ).all() as Array<{ id: string; updated_at: number }>;
    expect(rows.map((row) => [row.id, row.updated_at - future])).toEqual([["b", 0], ["a", 1], ["c", 2], ["chunk", 3]]);
    expect(database.prepare("SELECT seq FROM user_sync_state").get()).toEqual({ seq: future + 3 });
  });

  it("merges again when another device wrote the same window first", async () => {
    const { as, database, env } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("a", 10)] });
    // Between this request's read and its write, another request adds "b".
    const batch = env.DB.batch.bind(env.DB);
    let interfered = false;
    env.DB.batch = (async (statements: D1PreparedStatement[]) => {
      const results = await batch(statements);
      if (!interfered && results.some((result: any) => result?.results?.[0]?.payload)) {
        interfered = true;
        database.exec(`UPDATE location_chunk SET payload = json_insert(payload, '$[#]', json_array('b', ${T0 + 5}, 1.0, 2.0, NULL, 10, updated_at + 1)), sample_count = 2, updated_at = updated_at + 1`);
        database.exec("UPDATE user_sync_state SET seq = seq + 1");
      }
      return results;
    }) as typeof env.DB.batch;

    expect((await user.batch({ events: [event("c", 10, { startedAt: T0 + 9 })] })).body.data.changed).toBe(1);
    expect(interfered).toBe(true);
    expect((await user.sync()).ids.sort()).toEqual(["a", "b", "c"]);
  });

  it("does not bring back a sample deleted while an older upload of it is retried", async () => {
    const { as, env } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("a", 10), event("b", 10)] });
    const batch = env.DB.batch.bind(env.DB);
    let interfered = false;
    env.DB.batch = (async (statements: D1PreparedStatement[]) => {
      const results = await batch(statements);
      if (!interfered && results.some((result: any) => result?.results?.[0]?.payload)) {
        interfered = true;
        await user.batch({ deletions: [{ id: "a", deletedAt: 30, startedAt: T0 }] });
      }
      return results;
    }) as typeof env.DB.batch;

    const { body } = await user.batch({ events: [event("a", 20), event("c", 20)] });
    expect(interfered).toBe(true);
    expect(body.data).toMatchObject({ accepted: 1, changed: 1 });
    expect((await user.sync()).ids.sort()).toEqual(["b", "c"]);
  });

  it("writes a full batch of photo records with few statements and counts each change", async () => {
    let statements = 0;
    const { as, database } = setup(() => { statements += 1; });
    const user = as("user-1");
    const photos = Array.from({ length: MAX_BATCH_ITEMS }, (_, index) => photo(`p${index}`, 10));
    expect((await user.batch({ events: photos })).body.data).toMatchObject({ accepted: MAX_BATCH_ITEMS, changed: MAX_BATCH_ITEMS });
    expect(statements).toBeLessThan(20);
    expect(database.prepare("SELECT COUNT(DISTINCT updated_at) AS count FROM life_event").get()).toEqual({ count: MAX_BATCH_ITEMS });

    // Only the records that differ are written and counted.
    const again = photos.map((item, index) => index < 3 ? { ...item, updatedAt: 20, latitude: 1 } : item);
    expect((await user.batch({ events: again.slice(0, -1), deletions: [{ id: "p9", deletedAt: 30 }] })).body.data).toMatchObject({ changed: 3, deleted: 1 });
  });

  it("erases the payload of deleted records", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("p", 10, { photoCount: 2, accuracyMeters: 5 }), event("loc", 10)] });
    await user.batch({ deletions: [{ id: "p", deletedAt: 20 }, { id: "loc", deletedAt: 20 }] });

    expect(database.prepare("SELECT id, started_at, latitude, longitude, accuracy_meters, media_type, photo_count FROM life_event ORDER BY id").all())
      .toEqual(["loc", "p"].map((id) => ({ id, started_at: 0, latitude: null, longitude: null, accuracy_meters: null, media_type: null, photo_count: 0 })));
    expect(database.prepare("SELECT payload FROM location_chunk").get()).toEqual({ payload: "[]" });
    // A later edit still restores the full record.
    await user.batch({ events: [photo("p", 30, { photoCount: 2 })] });
    expect((await user.get("/events")).body.data).toMatchObject([{ id: "p", latitude: 35.6, photoCount: 2, mediaType: "photo" }]);
  });

  it("turns away new photo records past the account limit, but not updates or stale uploads", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("live", 10), photo("gone", 10)] });
    await user.batch({ deletions: [{ id: "gone", deletedAt: 20 }] });
    expect(database.prepare("SELECT photo_count FROM user_sync_state WHERE user_id = 'user-1'").get()).toEqual({ photo_count: 1 });
    // Pretend the account is one record short of the limit.
    database.exec(`UPDATE user_sync_state SET photo_count = ${MAX_PHOTO_EVENTS_PER_USER - 1} WHERE user_id = 'user-1'`);

    const response = await user.batch({
      events: [photo("live", 30), photo("gone", 15), photo("new-1", 10), photo("new-1", 11), photo("new-2", 10), event("sample", 10)],
    });
    expect(response.status).toBe(200);
    expect(response.body.data.rejected).toEqual([
      { kind: "event", index: 4, id: "new-2", message: "the account has reached its photo record limit" },
    ]);
    expect(database.prepare("SELECT id FROM life_event WHERE user_id = 'user-1' AND deleted_at IS NULL ORDER BY id").all())
      .toEqual([{ id: "live" }, { id: "new-1" }]);
    expect(database.prepare("SELECT photo_count FROM user_sync_state WHERE user_id = 'user-1'").get())
      .toEqual({ photo_count: MAX_PHOTO_EVENTS_PER_USER });
    expect((await user.sync()).ids.sort()).toEqual(["live", "new-1", "sample"]);
  });

  it("removes every row on delete-all without telling other devices to delete theirs", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("a", 10), photo("p", 10)] });
    await user.putPlaces([{ id: "home", name: "Home", latitude: 35, longitude: 139, updatedAt: 10 }]);
    await as("user-2").batch({ events: [event("other", 10)] });
    // Another device has already synced both records.
    const cursor = (await user.sync()).cursor!;

    const before = Date.now();
    expect(await user.deleteAll()).toBe(204);

    for (const table of ["life_event", "location_chunk", "place"]) {
      expect(database.prepare(`SELECT COUNT(*) AS count FROM ${table} WHERE user_id = 'user-1'`).get()).toEqual({ count: 0 });
    }
    // One request for the whole account, bounded by the deletion time.
    const cleanup = database.prepare("SELECT prefix, before_ms FROM photo_cleanup").all() as Array<{ prefix: string; before_ms: number }>;
    expect(cleanup.map((row) => row.prefix)).toEqual(["user-1/"]);
    expect(cleanup[0]!.before_ms).toBeGreaterThanOrEqual(before);
    expect(database.prepare("SELECT photo_count FROM user_sync_state WHERE user_id = 'user-1'").get()).toEqual({ photo_count: 0 });
    // The other device keeps its copy: nothing is announced as deleted.
    const changed = await user.sync(cursor);
    expect(changed).toMatchObject({ ids: [], deletedIds: [], deletions: [] });
    // Records created after the deletion are backed up as usual.
    expect((await user.batch({ events: [event("new", 20)] })).body.data.changed).toBe(1);
    expect((await user.sync(changed.cursor!)).ids).toEqual(["new"]);
    // Other users are untouched.
    expect((await as("user-2").sync()).ids).toEqual(["other"]);
  });

  it("purges tombstones, sessions, verifications and tokens past their retention", async () => {
    const { as, database, env } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("old", 10), photo("recent", 10), photo("active", 10)] });
    await user.batch({ deletions: [{ id: "old", deletedAt: 20 }, { id: "recent", deletedAt: 20 }] });
    const now = Date.now();
    database.exec(`UPDATE life_event SET deleted_at = ${now - TOMBSTONE_RETENTION_MS - 1} WHERE id = 'old'`);
    database.exec(`INSERT INTO session (id, expires_at, token, created_at, updated_at, user_id)
      VALUES ('expired', ${now - 1}, 't1', 0, 0, 'user-1'), ('valid', ${now + 60_000}, 't2', 0, 0, 'user-1')`);
    database.exec(`INSERT INTO verification (id, identifier, value, expires_at, created_at, updated_at)
      VALUES ('expired', 'reset', 'v', ${now - 1}, 0, 0)`);
    database.exec(`INSERT INTO api_token (token_hash, id, user_id, name, created_at, expires_at)
      VALUES ('hash-expired', 'expired', 'user-1', '', 0, ${now - 1}),
             ('hash-valid', 'valid', 'user-1', '', 0, ${now + 60_000})`);

    expect(await runMaintenance(env.DB, now)).toEqual({ tombstones: 1, corrections: 0, places: 0, sessions: 1, verifications: 1, apiTokens: 1 });
    expect(database.prepare("SELECT id FROM life_event ORDER BY id").all()).toEqual([{ id: "active" }, { id: "recent" }]);
    expect(database.prepare("SELECT id FROM session").all()).toEqual([{ id: "valid" }]);
    expect(database.prepare("SELECT id FROM api_token").all()).toEqual([{ id: "valid" }]);
  });

  it("marks authenticated responses as not cacheable", async () => {
    const { env } = setup();
    const app = new Hono<AppContext>();
    app.use("*", noStoreCache);
    app.use("*", async (c, next) => {
      c.set("user", { id: "user-1", email: "user-1@example.com", name: "user-1" });
      await next();
    });
    app.route("/", lifeEventRoutes);

    const response = await app.request("/events", {}, env);
    expect(response.status).toBe(200);
    expect(response.headers.get("Cache-Control")).toBe("no-store");
  });

  it("reads through indexes", () => {
    const { database } = setup();
    const plan = (sql: string) => (database.prepare(`EXPLAIN QUERY PLAN ${sql}`).all() as Array<{ detail: string }>).map((row) => row.detail).join(" ");
    expect(plan("SELECT user_id, id FROM life_event WHERE deleted_at IS NOT NULL AND deleted_at < 1 LIMIT 10")).toContain("life_event_tombstone_idx");
    expect(plan("SELECT id FROM life_event WHERE user_id = 'u' AND (updated_at, id) > (1, 'a') ORDER BY updated_at, id LIMIT 10")).toContain("life_event_user_sync_idx");
    expect(plan("SELECT bucket FROM location_chunk WHERE user_id = 'u' AND updated_at > 1 ORDER BY updated_at LIMIT 10")).toContain("location_chunk_user_sync_idx");
    expect(plan("SELECT bucket FROM location_chunk WHERE user_id = 'u' AND bucket > 1 ORDER BY bucket LIMIT 10")).not.toContain("SCAN");
    expect(plan("SELECT id FROM life_event WHERE user_id = 'u' AND id > 'a' ORDER BY id LIMIT 10")).not.toContain("SCAN");
  });

  it("pages a full sync and hands later writes to the incremental sync", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    database.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5001)
      INSERT INTO life_event (user_id, id, started_at, source, updated_at, client_updated_at)
      SELECT 'user-1', printf('e%05d', i), i, 'photo', i, i FROM n`);
    // The photo-count trigger has already created the row.
    database.exec("INSERT INTO user_sync_state (user_id, seq) VALUES ('user-1', 5001) ON CONFLICT(user_id) DO UPDATE SET seq = excluded.seq");
    // 30 windows of one sample each: more than one page of chunks.
    await user.batch({ events: Array.from({ length: 30 }, (_, index) => event(`s${index}`, 10, { startedAt: T0 + index * 6 * HOUR })) });
    const snapshot = (await user.get("/events/head")).body.data.cursor as string;

    const first = await user.get("/events");
    expect(first.body.data).toHaveLength(5000);
    expect(first.body.meta).toMatchObject({ full: true, hasMore: true, cursor: snapshot });

    // A write between pages belongs to a window already read or not: either
    // way it has a later sequence value and arrives after the snapshot cursor.
    await user.batch({ events: [event("late", 10, { startedAt: T0 + 1 })] });
    let page = first.body.meta.nextPage as string | null;
    const ids: string[] = [];
    let pages = 1;
    let cursor = "";
    while (page) {
      const next = await user.get(`/events?page=${encodeURIComponent(page)}`);
      ids.push(...next.body.data.map((row: { id: string }) => row.id));
      page = next.body.meta.nextPage;
      cursor = next.body.meta.cursor;
      pages += 1;
    }
    expect(pages).toBe(3);
    expect(cursor).toBe(snapshot);
    expect(ids.filter((id) => id.startsWith("s"))).toHaveLength(30);
    expect(ids).toContain("e05001");

    expect((await user.sync(cursor)).ids).toEqual(["late"]);
  });

  it("does not read location windows on a page filled with records", async () => {
    const statements: string[] = [];
    const { as, database } = setup((sql) => statements.push(sql));
    const user = as("user-1");
    database.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5000)
      INSERT INTO life_event (user_id, id, started_at, source, updated_at, client_updated_at)
      SELECT 'user-1', printf('e%05d', i), i, 'photo', i, i FROM n`);
    database.exec("INSERT INTO user_sync_state (user_id, seq) VALUES ('user-1', 5000) ON CONFLICT(user_id) DO UPDATE SET seq = excluded.seq");

    statements.length = 0;
    const first = await user.get("/events");
    expect(first.body.data).toHaveLength(5000);
    expect(first.body.meta.hasMore).toBe(true);
    // A megabyte of samples per window row would be read and discarded.
    expect(statements.some((sql) => sql.includes("location_chunk"))).toBe(false);

    // The page that finishes the records reads the windows with them.
    statements.length = 0;
    const next = await user.get(`/events?page=${encodeURIComponent(first.body.meta.nextPage)}`);
    expect(next.body.meta.hasMore).toBe(false);
    expect(statements.some((sql) => sql.includes("FROM location_chunk"))).toBe(true);
  });

  it("starts a full sync over for a page token it did not issue", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("a", 10)] });
    const legacy = await user.get(`/events?page=${encodeURIComponent("5001|5000|e05000")}`);
    expect(legacy.body.data.map((row: { id: string }) => row.id)).toEqual(["a"]);
    expect(legacy.body.meta.full).toBe(true);
  });

  it("pages an incremental sync without resending or skipping samples", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("before", 10)] });
    const cursor = (await user.sync()).cursor!;
    // 30 windows changed after the cursor, the first one also holding an older sample.
    for (let index = 0; index < 30; index += 1) {
      await user.batch({ events: [event(`n${index}`, 10, { startedAt: T0 + index * 6 * HOUR + 1 })] });
    }
    const changed = await user.sync(cursor);
    expect(changed.pages).toBe(2);
    expect(changed.ids).toEqual(Array.from({ length: 30 }, (_, index) => `n${index}`));
    expect(changed.cursor).toBe((await user.get("/events/head")).body.data.cursor);
  });

  it("turns away samples for a window that is full", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("a", 10)] });
    database.exec(`UPDATE location_chunk SET payload = json_insert(payload, '$[#]', json_array('${"p".repeat(MAX_CHUNK_BYTES)}', ${T0}, 1.0, 1.0, NULL, 1, 1))`);
    const result = await user.batch({ events: [event("b", 10)] });
    expect(result.body.data).toMatchObject({ accepted: 0, changed: 0 });
    expect(result.body.data.rejected).toMatchObject([{ kind: "event", index: 0, id: "b" }]);
  });

  it("syncs place names with last-writer-wins", async () => {
    const { as } = setup();
    const user = as("user-1");
    const home = { id: "home", name: " Home ", latitude: 35.6, longitude: 139.7, updatedAt: 10 };
    expect((await user.putPlaces([home, { id: "bad", name: "", latitude: 0, longitude: 0, updatedAt: 1 }])).body.data).toEqual({
      accepted: 1,
      rejected: [{ kind: "place", index: 1, id: "bad", message: "name is required" }],
    });
    await user.putPlaces([{ ...home, name: "Old", updatedAt: 5 }]);
    expect((await user.get("/places")).body.data).toEqual([{ id: "home", name: "Home", latitude: 35.6, longitude: 139.7, updatedAt: 10, deleted: false }]);

    await user.putPlaces([{ ...home, updatedAt: 20, deleted: true }]);
    expect((await user.get("/places")).body.data).toEqual([{ id: "home", name: "", latitude: 0, longitude: 0, updatedAt: 20, deleted: true }]);
    expect((await as("user-2").get("/places")).body.data).toEqual([]);
  });

  it("moves the sync cursor when places change", async () => {
    const { as } = setup();
    const user = as("user-1");
    await user.batch({ events: [event("a", 10)] });
    const head = (await user.get("/events/head")).body.data.cursor as string;
    await user.putPlaces([{ id: "home", name: "Home", latitude: 35, longitude: 139, updatedAt: 10 }]);
    const after = (await user.get("/events/head")).body.data.cursor as string;
    expect(after).not.toBe(head);
    await user.putPlaces([{ id: "home", name: "Home", latitude: 35, longitude: 139, updatedAt: 20 }]);
    expect((await user.get("/events/head")).body.data.cursor).not.toBe(after);
  });

  it("counts only new live places against the place limit", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    database.exec(`WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < ${MAX_PLACES - 1})
      INSERT INTO place (user_id, id, name, latitude, longitude, updated_at, deleted)
      SELECT 'user-1', 'p' || i, 'P', 35, 139, 1, 0 FROM n`);
    const place = (id: string, extra: Record<string, unknown> = {}) => ({ id, name: "P", latitude: 35, longitude: 139, updatedAt: 10, ...extra });

    // Updating a stored place takes no capacity.
    expect((await user.putPlaces([place("p0")])).body.data).toEqual({ accepted: 1 });
    // A new live place does not fit.
    const full = await user.putPlaces([place("new")]);
    expect(full.status).toBe(507);
    expect(full.body.error.code).toBe("storage_limit");
    // A tombstone takes no capacity either.
    expect((await user.putPlaces([place("gone", { name: "", deleted: true })])).body.data).toEqual({ accepted: 1 });
    // Deleting a stored place frees its slot.
    expect((await user.putPlaces([place("p1", { name: "", deleted: true })])).body.data).toEqual({ accepted: 1 });
    expect((await user.putPlaces([place("new")])).body.data).toEqual({ accepted: 1 });
    expect(database.prepare("SELECT COUNT(*) AS count FROM place WHERE user_id = 'user-1' AND deleted = 0").get())
      .toEqual({ count: MAX_PLACES });
  });

  it("nets a same-batch place deletion and counts a place revived from a tombstone", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    database.exec(`WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < ${MAX_PLACES - 1})
      INSERT INTO place (user_id, id, name, latitude, longitude, updated_at, deleted)
      SELECT 'user-1', 'p' || i, 'P', 35, 139, 1, 0 FROM n`);
    // A tombstone sits outside the live count.
    database.exec(`INSERT INTO place (user_id, id, name, latitude, longitude, updated_at, deleted)
      VALUES ('user-1', 'gone', '', 0, 0, 1, 1)`);
    const place = (id: string, extra: Record<string, unknown> = {}) => ({ id, name: "P", latitude: 35, longitude: 139, updatedAt: 10, ...extra });

    // At the cap, deleting one place and adding another in one batch makes room.
    expect((await user.putPlaces([place("p1", { name: "", deleted: true }), place("new")])).body.data).toEqual({ accepted: 2 });
    expect(database.prepare("SELECT COUNT(*) AS count FROM place WHERE user_id = 'user-1' AND deleted = 0").get())
      .toEqual({ count: MAX_PLACES });

    // Bringing a tombstone back takes a live slot like any new place.
    const full = await user.putPlaces([place("gone")]);
    expect(full.status).toBe(507);
    expect(full.body.error.code).toBe("storage_limit");
  });

  it("purges deleted places past their retention and keeps live ones", async () => {
    const { as, database, env } = setup();
    const user = as("user-1");
    await user.putPlaces([
      { id: "gone", name: "", latitude: 0, longitude: 0, updatedAt: 10, deleted: true },
      { id: "home", name: "Home", latitude: 35, longitude: 139, updatedAt: 10 },
    ]);
    const now = Date.now();
    database.exec(`UPDATE place SET updated_at = ${now - TOMBSTONE_RETENTION_MS - 1} WHERE id = 'gone'`);

    expect((await runMaintenance(env.DB, now)).places).toBe(1);
    expect(database.prepare("SELECT id FROM place ORDER BY id").all()).toEqual([{ id: "home" }]);
  });

  it("moves existing location rows into chunks and keeps cursors valid", async () => {
    const database = new DatabaseSync(":memory:");
    migrate(database, "", "0018");
    database.exec(`INSERT INTO "user" (id, name, email, created_at, updated_at) VALUES ('user-1', 'One', 'one@example.com', 0, 0)`);
    database.exec(`INSERT INTO life_event (user_id, id, started_at, latitude, longitude, accuracy_meters, source, updated_at, client_updated_at, deleted_at, media_type, photo_count) VALUES
      ('user-1', 'l1', ${T0}, 35.5, 139.5, 12.5, 'location', 100, 90, NULL, NULL, 0),
      ('user-1', 'l2', ${T0 + 0.5}, 35.6, 139.6, NULL, 'location', 101, 91, NULL, NULL, 0),
      ('user-1', 'l3', ${T0 + 6 * HOUR}, 35.7, 139.7, NULL, 'location', 102, 92, NULL, NULL, 0),
      ('user-1', 'p1', ${T0}, 35.8, 139.8, NULL, 'photo', 103, 93, NULL, 'photo', 2),
      ('user-1', 'gone', 0, NULL, NULL, NULL, 'location', 104, 94, 104, NULL, 0)`);
    database.exec("INSERT INTO photo_preview (user_id, event_id, digest) VALUES ('user-1', 'p1', 'd')");
    migrate(database, "0018_photo_preview_index.sql", "9999");

    expect(database.prepare("SELECT bucket, sample_count, updated_at FROM location_chunk ORDER BY bucket").all())
      .toEqual([{ bucket: T0 / (6 * HOUR), sample_count: 2, updated_at: 101 }, { bucket: T0 / (6 * HOUR) + 1, sample_count: 1, updated_at: 102 }]);
    expect(database.prepare("SELECT id FROM life_event ORDER BY id").all()).toEqual([{ id: "gone" }, { id: "p1" }]);
    expect(database.prepare("SELECT seq, chunk_count, preview_count FROM user_sync_state").get()).toEqual({ seq: 104, chunk_count: 2, preview_count: 1 });

    const app = new Hono<AppContext>();
    app.use("*", async (c, next) => { c.set("user", { id: "user-1", email: "", name: "" }); await next(); });
    app.route("/", lifeEventRoutes);
    const get = async (path: string) => await (await app.request(path, {}, { DB: d1(database) })).json() as any;

    const full = await get("/events");
    expect(full.data.find((row: any) => row.id === "l1")).toMatchObject({ startedAt: T0, latitude: 35.5, longitude: 139.5, accuracyMeters: 12.5, updatedAt: 90, source: "location" });
    expect(full.data.map((row: any) => row.id).sort()).toEqual(["l1", "l2", "l3", "p1"]);
    // The old tombstone still stops re-uploads but is not applied to other devices.
    expect(full.meta).toMatchObject({ deletedIds: ["gone"], deletions: [] });
    // A device that had synced up to l1 receives the rest, not l1 again.
    const rest = await get(`/events?cursor=${encodeURIComponent("100|l1")}`);
    expect(rest.data.map((row: any) => row.id).sort()).toEqual(["l2", "l3", "p1"]);
    expect(rest.meta.deletedIds).toEqual(["gone"]);
  });

  it("stores previews once and removes the ones a record no longer contains", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const stored = new Map<string, Uint8Array>();
    const bucket = {
      put: async (key: string, value: Uint8Array) => { stored.set(key, value); },
      delete: async (keys: string[]) => { keys.forEach((key) => stored.delete(key)); },
    } as unknown as R2Bucket;
    const app = new Hono<AppContext>();
    app.use("*", async (c, next) => {
      c.set("user", { id: "user-1", email: "user-1@example.com", name: "user-1" });
      await next();
    });
    app.route("/", photoRoutes);
    const bindings = { ...env, PHOTO_PREVIEWS: bucket };
    const upload = async (byte: number) => {
      const bytes = new Uint8Array([0xff, 0xd8, 0xff, byte]);
      const digest = Array.from(new Uint8Array(await crypto.subtle.digest("SHA-256", bytes)), (value) => value.toString(16).padStart(2, "0")).join("");
      const response = await app.request(`/photos/pic/${digest}`, { method: "PUT", headers: { "Content-Type": "image/jpeg" }, body: bytes }, bindings);
      expect(response.status).toBe(204);
      return digest;
    };
    const first = await upload(1);
    const second = await upload(2);
    await upload(2);
    expect(database.prepare("SELECT preview_count FROM user_sync_state").get()).toEqual({ preview_count: 2 });

    // The photo behind `first` was deleted from the library.
    const manifest = await app.request("/photos/pic", {
      method: "PUT", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ digests: [second] }),
    }, bindings);
    expect(await manifest.json()).toEqual({ data: { removed: 1 } });
    expect(database.prepare("SELECT digest FROM photo_preview").all()).toEqual([{ digest: second }]);
    // The image itself is left to the cleanup job, queued once for the record.
    expect(database.prepare("SELECT prefix FROM photo_cleanup").all()).toEqual([{ prefix: "user-1/pic/" }]);
    expect(stored.size).toBe(2);
    expect(database.prepare("SELECT preview_count FROM user_sync_state").get()).toEqual({ preview_count: 1 });
    expect(first).not.toBe(second);

    const invalid = await app.request("/photos/pic", {
      method: "PUT", headers: { "Content-Type": "application/json" }, body: JSON.stringify({ digests: ["nope"] }),
    }, bindings);
    expect(invalid.status).toBe(400);
  });

  it("lists previews from D1 and records legacy R2 objects once", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [event("pic", 10, { source: "photo" })] });
    const digest = "a".repeat(64);
    let listCalls = 0;
    const bucket = {
      list: async () => {
        listCalls += 1;
        return { objects: [{ key: `user-1/pic/${digest}.jpg` }], truncated: false };
      },
    } as unknown as R2Bucket;
    const app = new Hono<AppContext>();
    app.use("*", async (c, next) => {
      c.set("user", { id: "user-1", email: "user-1@example.com", name: "user-1" });
      await next();
    });
    app.route("/", photoRoutes);
    const list = async () => (await (await app.request("/photos/pic", {}, { ...env, PHOTO_PREVIEWS: bucket })).json() as any).data;

    expect(await list()).toEqual([digest]);
    expect(await list()).toEqual([digest]);
    expect(listCalls).toBe(1);
    expect(database.prepare("SELECT digest FROM photo_preview").all()).toEqual([{ digest }]);
  });
});

describe("photo preview storage", () => {
  it("leaves a dropped preview to the cleanup job, which retries an R2 failure", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    state.clock = Date.now() - 60_000;
    const first = await photos.upload(1);
    const second = await photos.upload(2);

    expect(await photos.manifest([second.digest])).toEqual({ data: { removed: 1 } });
    expect(database.prepare("SELECT digest FROM photo_preview").all()).toEqual([{ digest: second.digest }]);
    expect(objects.has(`user-1/pic/${first.digest}.jpg`)).toBe(true);
    expect(database.prepare("SELECT prefix FROM photo_cleanup").all()).toEqual([{ prefix: "user-1/pic/" }]);

    state.failDeletes = true;
    await expect(purgePhotoCleanup(env.DB, bucket)).rejects.toThrow("R2 unavailable");
    state.failDeletes = false;
    expect(await purgePhotoCleanup(env.DB, bucket)).toBe(1);
    expect([...objects.keys()]).toEqual([`user-1/pic/${second.digest}.jpg`]);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_cleanup").get()).toEqual({ count: 0 });
  });

  it("keeps a preview recorded again even when it looks older than the cleanup request", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    // R2's clock stays behind the Worker's, so the upload time bounds nothing.
    state.clock = Date.now() - 60_000;
    const first = await photos.upload(1);
    await photos.upload(2);
    await photos.manifest([]);
    expect((await photos.upload(1)).status).toBe(204);
    // Objects nothing lists, under the same record and under the whole account.
    const orphan = `user-1/pic/${"e".repeat(64)}.jpg`;
    objects.set(orphan, state.clock);
    database.exec(`INSERT INTO photo_cleanup (prefix, before_ms) VALUES ('user-1/', ${Date.now()})`);

    await purgePhotoCleanup(env.DB, bucket);
    expect([...objects.keys()]).toEqual([`user-1/pic/${first.digest}.jpg`]);
    expect(await photos.list()).toEqual([first.digest]);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_cleanup").get()).toEqual({ count: 0 });
  });

  it("keeps an unrecorded image uploaded after the cleanup request", async () => {
    const { env } = setup();
    const { objects, bucket } = fakeBucket();
    const requested = Date.now();
    objects.set(`user-1/pic/${"a".repeat(64)}.jpg`, requested - HOUR);
    objects.set(`user-1/pic/${"b".repeat(64)}.jpg`, requested + HOUR);
    await env.DB.prepare("INSERT INTO photo_cleanup (prefix, before_ms) VALUES ('user-1/pic/', ?1)").bind(requested).run();

    await purgePhotoCleanup(env.DB, bucket);
    expect([...objects.keys()]).toEqual([`user-1/pic/${"b".repeat(64)}.jpg`]);
  });

  it("removes the images of a delete-all with one resumable request and keeps later uploads", async () => {
    const { as, database, env } = setup();
    const user = as("user-1");
    const { objects, bucket } = fakeBucket();
    const old = Date.now() - HOUR;
    for (let index = 0; index < 10_500; index += 1) objects.set(`user-1/e${String(index).padStart(5, "0")}/${"a".repeat(64)}.jpg`, old);
    objects.set(`user-2/other/${"b".repeat(64)}.jpg`, old);
    expect(await user.deleteAll()).toBe(204);
    // Uploaded after the deletion, in the middle of the key range.
    const later = `user-1/e05000/${"c".repeat(64)}.jpg`;
    objects.set(later, Date.now() + 60_000);

    await runMaintenance(env.DB, Date.now(), bucket);
    // One run lists 10 pages of the prefix (the later upload among them is
    // kept) and remembers where it stopped.
    expect(objects.size).toBe(10_502 - 9_999);
    expect(database.prepare("SELECT prefix, start_after IS NOT NULL AS resumes FROM photo_cleanup").all()).toEqual([{ prefix: "user-1/", resumes: 1 }]);

    await runMaintenance(env.DB, Date.now(), bucket);
    expect([...objects.keys()].sort()).toEqual([later, `user-2/other/${"b".repeat(64)}.jpg`]);
    // Its upload may still be about to record it, so the request stays queued.
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_cleanup").get()).toEqual({ count: 1 });
    objects.set(later, Date.now() - UNRECORDED_GRACE_MS - 1);
    await runMaintenance(env.DB, Date.now(), bucket);
    expect([...objects.keys()]).toEqual([`user-2/other/${"b".repeat(64)}.jpg`]);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_cleanup").get()).toEqual({ count: 0 });
  });

  it("does not drop a newer deletion request while an older one is cleaned", async () => {
    const { database, env } = setup();
    const { objects, bucket } = fakeBucket();
    objects.set("user-1/a/x.jpg", 5);
    database.exec("INSERT INTO photo_cleanup (prefix, before_ms) VALUES ('user-1/', 10)");
    const list = bucket.list.bind(bucket);
    // An account deletion arrives while the job is listing.
    (bucket as any).list = async (options: R2ListOptions) => {
      database.exec("INSERT INTO photo_cleanup (prefix, before_ms) VALUES ('user-1/', NULL) ON CONFLICT(prefix) DO UPDATE SET before_ms = NULL, start_after = NULL");
      return list(options);
    };
    await purgePhotoCleanup(env.DB, bucket);
    expect(database.prepare("SELECT prefix, before_ms FROM photo_cleanup").all()).toEqual([{ prefix: "user-1/", before_ms: null }]);
  });

  it("still handles record prefixes queued before cleanup requests had a time bound", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("live", 10)] });
    const { objects, bucket } = fakeBucket();
    objects.set("user-1/gone/x.jpg", Date.now() + HOUR);
    objects.set("user-1/live/y.jpg", 0);
    database.exec("INSERT INTO photo_cleanup (prefix) VALUES ('user-1/gone/'), ('user-1/live/')");

    expect(await purgePhotoCleanup(env.DB, bucket)).toBe(2);
    expect([...objects.keys()]).toEqual(["user-1/live/y.jpg"]);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_cleanup").get()).toEqual({ count: 0 });
  });

  it("enforces the preview limit in the statement that records an upload", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    database.exec(`UPDATE user_sync_state SET preview_count = ${MAX_PREVIEWS_PER_USER - 1} WHERE user_id = 'user-1'`);
    // Another upload is recorded after this one passed the early check.
    state.onPut = () => database.exec(`UPDATE user_sync_state SET preview_count = ${MAX_PREVIEWS_PER_USER} WHERE user_id = 'user-1'`);
    const rejected = await photos.upload(1);
    expect(rejected.status).toBe(507);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_preview").get()).toEqual({ count: 0 });
    expect(database.prepare("SELECT preview_count FROM user_sync_state").get()).toEqual({ preview_count: MAX_PREVIEWS_PER_USER });
    // The image it stored is removed by the cleanup job.
    expect(objects.size).toBe(1);
    await purgePhotoCleanup(env.DB, bucket);
    expect(objects.size).toBe(0);

    state.onPut = () => {};
    database.exec(`UPDATE user_sync_state SET preview_count = ${MAX_PREVIEWS_PER_USER - 1} WHERE user_id = 'user-1'`);
    expect((await photos.upload(2)).status).toBe(204);
    expect((await photos.upload(2)).status).toBe(204);
    expect((await photos.upload(3)).status).toBe(507);
    expect(database.prepare("SELECT preview_count FROM user_sync_state").get()).toEqual({ preview_count: MAX_PREVIEWS_PER_USER });
  });

  it("removes every image of a record deleted after a manifest queued it", async () => {
    const { as, env } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("pic", 10)] });
    const { objects, state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    await photos.upload(1);
    await photos.manifest([]);
    // Uploaded after the time the manifest's cleanup request covers.
    state.clock = Date.now() + 60_000;
    expect((await photos.upload(2)).status).toBe(204);
    await user.batch({ deletions: [{ id: "pic", deletedAt: 20 }] });
    await purgePhotoCleanup(env.DB, bucket);
    expect([...objects.keys()]).toEqual([]);
  });

  it("does not record an upload while the cleanup job removes the same image", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    state.clock = Date.now() - 60_000;
    const { digest } = await photos.upload(1);
    await photos.manifest([]);
    // The same image arrives between the job's last check and its deletion.
    const remove = bucket.delete.bind(bucket);
    let during: number | undefined;
    (bucket as any).delete = async (keys: string[]) => {
      during ??= (await photos.upload(1)).status;
      return remove(keys);
    };
    await purgePhotoCleanup(env.DB, bucket);
    expect(during).toBe(503);
    expect(objects.size).toBe(0);
    expect(await photos.list()).toEqual([]);

    // Once the lock has expired the retry is stored and listed again.
    database.exec(`UPDATE photo_cleanup_lock SET locked_until = locked_until - ${CLEANUP_LOCK_MS}`);
    expect((await photos.upload(1)).status).toBe(204);
    expect(await photos.list()).toEqual([digest]);
    await purgePhotoCleanup(env.DB, bucket);
    expect([...objects.keys()]).toEqual([`user-1/pic/${digest}.jpg`]);
  });

  it("removes a dropped image even when R2's clock ran ahead of the request", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    state.clock = Date.now() + 60_000;
    const { digest } = await photos.upload(1);
    await photos.manifest([]);
    expect(await photos.list()).toEqual([]);
    await purgePhotoCleanup(env.DB, bucket);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_cleanup").get()).toEqual({ count: 1 });
    objects.set(`user-1/pic/${digest}.jpg`, Date.now() - UNRECORDED_GRACE_MS - 1);
    await purgePhotoCleanup(env.DB, bucket);
    expect(objects.size).toBe(0);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_cleanup").get()).toEqual({ count: 0 });
  });

  it("stops serving a dropped preview before its image is removed", async () => {
    const { as, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, bucket } = fakeBucket();
    (bucket as any).get = async (key: string) => objects.has(key) ? { body: "image" } : null;
    const photos = photoApp(env, bucket);
    const { digest } = await photos.upload(1);
    expect(await photos.image(digest)).toBe(200);
    await photos.manifest([]);
    expect(objects.size).toBe(1);
    expect(await photos.image(digest)).toBe(404);
  });

  it("does not list an image whose record was deleted while it was being stored", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    state.onPut = () => database.exec("UPDATE life_event SET deleted_at = 20 WHERE id = 'pic'");
    expect((await photos.upload(1)).status).toBe(404);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_preview").get()).toEqual({ count: 0 });
    expect(database.prepare("SELECT preview_count FROM user_sync_state").get()).toEqual({ preview_count: 0 });
    await purgePhotoCleanup(env.DB, bucket);
    expect(objects.size).toBe(0);
  });

  it("removes expired sessions even when R2 fails", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { state, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    state.clock = Date.now() - 60_000;
    await photos.upload(1);
    await photos.manifest([]);
    database.exec("INSERT INTO verification (id, identifier, value, expires_at, created_at, updated_at) VALUES ('v', 'i', 'x', 1, 1, 1)");
    state.failDeletes = true;
    await expect(runMaintenance(env.DB, Date.now(), bucket)).rejects.toThrow("R2 unavailable");
    expect(database.prepare("SELECT COUNT(*) AS count FROM verification").get()).toEqual({ count: 0 });
  });

  it("records legacy images only up to the preview limit and skips queued ones", async () => {
    const { as, database, env } = setup();
    await as("user-1").batch({ events: [photo("pic", 10)] });
    const { objects, bucket } = fakeBucket();
    const photos = photoApp(env, bucket);
    for (const letter of ["a", "b", "c"]) objects.set(`user-1/pic/${letter.repeat(64)}.jpg`, 0);
    database.exec(`UPDATE user_sync_state SET preview_count = ${MAX_PREVIEWS_PER_USER - 1} WHERE user_id = 'user-1'`);

    expect(await photos.list()).toHaveLength(1);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_preview").get()).toEqual({ count: 1 });
    expect(database.prepare("SELECT preview_count FROM user_sync_state").get()).toEqual({ preview_count: MAX_PREVIEWS_PER_USER });

    // An image waiting for a delete-all cleanup is not listed again.
    database.exec("DELETE FROM photo_preview; UPDATE user_sync_state SET preview_count = 0");
    database.exec(`INSERT INTO photo_cleanup (prefix, before_ms) VALUES ('user-1/', ${Date.now()})`);
    objects.set(`user-1/pic/${"d".repeat(64)}.jpg`, Date.now() + HOUR);
    expect(await photos.list()).toEqual(["d".repeat(64)]);
  });
});

describe("place storage", () => {
  const tombstones = (database: DatabaseSync, count: number) => database.exec(`
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ${count})
    INSERT INTO place (user_id, id, name, latitude, longitude, updated_at, deleted)
    SELECT 'user-1', printf('t%05d', i), '', 0, 0, i, 1 FROM n`);

  it("keeps only the newest tombstones and lists every live place", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    tombstones(database, MAX_PLACE_TOMBSTONES + 5);
    await user.putPlaces([{ id: "home", name: "Home", latitude: 35, longitude: 139, updatedAt: 1 }]);

    // Written before the cap: the list holds the newest tombstones.
    let listed = (await user.get("/places")).body.data as Array<{ id: string; deleted: boolean }>;
    expect(listed[0]).toMatchObject({ id: "home", deleted: false });
    expect(listed.filter((place) => place.deleted)).toHaveLength(MAX_PLACE_TOMBSTONES);
    expect(listed.some((place) => place.id === "t00005")).toBe(false);

    // The next deletion evicts the oldest down to the cap.
    await user.putPlaces([{ id: "home", name: "", latitude: 0, longitude: 0, updatedAt: 100_000, deleted: true }]);
    expect(database.prepare("SELECT COUNT(*) AS count, MIN(updated_at) AS oldest FROM place WHERE deleted = 1").get())
      .toEqual({ count: MAX_PLACE_TOMBSTONES, oldest: 7 });
    listed = (await user.get("/places")).body.data;
    expect(listed).toHaveLength(MAX_PLACE_TOMBSTONES);
    expect(listed.some((place) => place.id === "home" && place.deleted)).toBe(true);
  });

  it("lists live places beyond the old combined row limit", async () => {
    const { as, database } = setup();
    database.exec(`WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < ${MAX_PLACES})
      INSERT INTO place (user_id, id, name, latitude, longitude, updated_at, deleted)
      SELECT 'user-1', printf('p%05d', i), 'P', 35, 139, 1, 0 FROM n`);
    tombstones(database, MAX_PLACE_TOMBSTONES);
    const listed = (await as("user-1").get("/places")).body.data as Array<{ deleted: boolean }>;
    expect(listed.filter((place) => !place.deleted)).toHaveLength(MAX_PLACES);
    expect(listed.filter((place) => place.deleted)).toHaveLength(MAX_PLACE_TOMBSTONES);
  });

  it("lets a later server-side edit win even within the same millisecond", async () => {
    const { database, env } = setup();
    const place = { id: "home", name: "Home", latitude: 35, longitude: 139, updatedAt: 1_000, deleted: false };
    await writePlaces(env.DB, "user-1", [place], { serverClock: true });
    await writePlaces(env.DB, "user-1", [{ ...place, name: "First" }], { serverClock: true });
    await writePlaces(env.DB, "user-1", [{ ...place, name: "Second" }], { serverClock: true });
    expect(database.prepare("SELECT name, updated_at FROM place").get()).toEqual({ name: "Second", updated_at: 1_002 });

    // A device clock far ahead does not make a later edit disappear either.
    database.exec("UPDATE place SET updated_at = 9000000000000");
    await writePlaces(env.DB, "user-1", [{ ...place, name: "Third" }], { serverClock: true });
    expect(database.prepare("SELECT name, updated_at FROM place").get()).toEqual({ name: "Third", updated_at: 9000000000001 });

    // An edit computed from an older copy writes nothing.
    await expect(writePlaces(env.DB, "user-1", [{ ...place, name: "Old basis" }], { serverClock: true, basis: [place] })).rejects.toThrow(PlaceConflictError);
    expect(database.prepare("SELECT name FROM place").get()).toEqual({ name: "Third" });

    // Client writes keep last-writer-wins on the client clock.
    await writePlaces(env.DB, "user-1", [{ ...place, name: "Stale", updatedAt: 9000000000001 }]);
    expect(database.prepare("SELECT name FROM place").get()).toEqual({ name: "Third" });
  });
});

describe("full sync paging", () => {
  const windows = (database: DatabaseSync, sizes: number[]) => {
    const insert = database.prepare("INSERT INTO location_chunk (user_id, bucket, payload, sample_count, updated_at) VALUES ('user-1', ?, ?, ?, ?)");
    sizes.forEach((size, bucket) => {
      const samples = Array.from({ length: size }, (_, index) => [`w${bucket}-${index}`, T0 + bucket * 6 * HOUR + index, 35, 139, null, 1, bucket + 1]);
      insert.run(bucket, JSON.stringify(samples), size, bucket + 1);
    });
    database.exec(`INSERT INTO user_sync_state (user_id, seq) VALUES ('user-1', ${sizes.length}) ON CONFLICT(user_id) DO UPDATE SET seq = excluded.seq`);
  };
  const pages = async (user: ReturnType<ReturnType<typeof setup>["as"]>) => {
    const result: string[][] = [];
    let path = "/events";
    for (;;) {
      const { body } = await user.get(path);
      result.push(body.data.map((row: { id: string }) => row.id));
      if (!body.meta.nextPage) return result;
      path = `/events?page=${encodeURIComponent(body.meta.nextPage)}`;
    }
  };

  it("stops adding windows before a page exceeds its size", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("p1", 10), photo("p2", 10)] });
    database.exec("DELETE FROM location_chunk");
    windows(database, [2_000, 2_000, 2_000, 6_000, 10, 10]);

    const result = await pages(user);
    expect(result.map((page) => page.length)).toEqual([4_002, 2_000, 6_000, 20]);
    const ids = result.flat();
    expect(new Set(ids).size).toBe(ids.length);
    expect(ids).toHaveLength(2 + 12_020);
  });

  it("starts the windows on the next page when the first does not fit beside the records", async () => {
    const { as, database } = setup();
    const user = as("user-1");
    await user.batch({ events: [photo("p1", 10)] });
    windows(database, [5_000, 1]);

    const result = await pages(user);
    expect(result.map((page) => page.length)).toEqual([1, 5_000, 1]);
  });
});
