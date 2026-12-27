/// <reference types="node" />
import { createHash } from "node:crypto";
import { DatabaseSync } from "node:sqlite";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import { app } from "../src/index";
import type { AppContext } from "../src/lib/auth";
import { lifeEventRoutes } from "../src/lib/life-events";
import { CLEANUP_LOCK_MS, photoRoutes, purgePhotoCleanup, UNRECORDED_GRACE_MS } from "../src/lib/photos";
import { MAX_CLIP_BYTES, MAX_CLIP_BYTES_PER_USER, MAX_FRAMES_PER_VIDEO, parseRange, videoRoutes } from "../src/lib/videos";
import { d1, migrate } from "./support/sqlite-d1";

const sha256 = (bytes: Uint8Array) => createHash("sha256").update(bytes).digest("hex");
const jpeg = (byte: number) => new Uint8Array([0xff, 0xd8, 0xff, byte]);
const mp4 = (byte: number, size = 100) => new Uint8Array(size).fill(byte);

function setup() {
  const database = new DatabaseSync(":memory:");
  migrate(database, "", "9999");
  database.exec("PRAGMA foreign_keys = ON");
  database.exec(`INSERT INTO "user" (id, name, email, created_at, updated_at)
    VALUES ('user-1', 'One', 'one@example.com', 0, 0), ('user-2', 'Two', 'two@example.com', 0, 0)`);
  const objects = new Map<string, { bytes: Uint8Array<ArrayBuffer>; uploaded: number }>();
  const state = { onPut: async () => {}, clock: () => Date.now() };
  const bucket = {
    put: async (key: string, value: Uint8Array<ArrayBuffer> | ReadableStream, options?: R2PutOptions) => {
      const bytes = new Uint8Array(await new Response(value).arrayBuffer());
      if (options?.sha256 && options.sha256 !== sha256(bytes)) throw new Error("put: The SHA-256 checksum you specified did not match");
      await state.onPut();
      objects.set(key, { bytes, uploaded: state.clock() });
      return { key, size: bytes.length, uploaded: new Date(state.clock()) };
    },
    get: async (key: string, options?: { range?: { offset: number; length: number } }) => {
      const object = objects.get(key);
      if (!object) return null;
      const { offset = 0, length = object.bytes.length } = options?.range ?? {};
      return { body: object.bytes.slice(offset, offset + length) };
    },
    delete: async (keys: string[]) => { keys.forEach((key) => objects.delete(key)); },
    list: async ({ prefix = "" }: R2ListOptions) => ({
      objects: [...objects.keys()].filter((key) => key.startsWith(prefix)).sort().map((key) => ({ key, uploaded: new Date(objects.get(key)!.uploaded) })),
      truncated: false,
    }),
  } as unknown as R2Bucket;
  const env = { DB: d1(database), PHOTO_PREVIEWS: bucket };
  const as = (userId: string) => {
    const routes = new Hono<AppContext>();
    routes.use("*", async (c, next) => {
      c.set("user", { id: userId, email: `${userId}@example.com`, name: userId });
      await next();
    });
    routes.route("/", lifeEventRoutes);
    routes.route("/", videoRoutes);
    routes.route("/", photoRoutes);
    const request = (path: string, init?: RequestInit) => routes.request(path, init, env);
    const put = (path: string, type: string, body: Uint8Array<ArrayBuffer>) =>
      request(path, { method: "PUT", headers: { "Content-Type": type, "Content-Length": String(body.length) }, body });
    return {
      request,
      json: (path: string, method: string, body: unknown) => request(path, { method, headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }),
      poster: async (byte: number) => {
        const digest = sha256(jpeg(byte));
        expect((await put(`/photos/vid/${digest}`, "image/jpeg", jpeg(byte))).status).toBe(204);
        return digest;
      },
      frame: async (poster: string, position: number | string, byte: number, digest = sha256(jpeg(byte))) =>
        (await put(`/photos/vid/${poster}/frames/${position}/${digest}`, "image/jpeg", jpeg(byte))).status,
      clip: async (poster: string, bytes: Uint8Array<ArrayBuffer>, durationMs: number | string = 5000, digest = sha256(bytes)) =>
        (await put(`/photos/vid/${poster}/clip/${digest}?durationMs=${durationMs}`, "video/mp4", bytes)).status,
      videos: async () => (await (await request("/photos/vid/videos")).json() as any).data,
    };
  };
  const withVideo = async () => {
    const user = as("user-1");
    await user.json("/events/batch", "POST", { events: [{ id: "vid", startedAt: 1_000, source: "photo", mediaType: "video", photoCount: 2, updatedAt: 1 }] });
    return { user, poster: await user.poster(1) };
  };
  return { database, env, bucket, objects, state, as, withVideo };
}

describe("video media", () => {
  it("stores frames and one clip under the poster and keeps the first of each", async () => {
    const { withVideo, objects } = setup();
    const { user, poster } = await withVideo();
    expect(await user.videos()).toEqual([]);
    expect(await user.frame(poster, 3000, 11)).toBe(204);
    expect(await user.frame(poster, 1000, 10)).toBe(204);
    expect(await user.clip(poster, mp4(1))).toBe(204);
    const stored = objects.size;
    // Another encoding of the same frame or clip is accepted and dropped.
    expect(await user.frame(poster, 1000, 12)).toBe(204);
    expect(await user.clip(poster, mp4(2))).toBe(204);
    expect(objects.size).toBe(stored);
    expect(await user.videos()).toEqual([{
      poster,
      frames: [{ positionMs: 1000, digest: sha256(jpeg(10)) }, { positionMs: 3000, digest: sha256(jpeg(11)) }],
      clip: { digest: sha256(mp4(1)), sizeBytes: 100, durationMs: 5000 },
    }]);
    // Apps that know nothing of frames still see one preview.
    expect((await (await user.request("/photos/vid")).json() as any).data).toEqual([poster]);

    const image = await user.request(`/photos/vid/${poster}/frames/1000/${sha256(jpeg(10))}`);
    expect(new Uint8Array(await image.arrayBuffer())).toEqual(jpeg(10));
    expect((await user.request(`/photos/vid/${poster}/frames/1000/${sha256(jpeg(11))}`)).status).toBe(404);
  });

  it("refuses what does not fit", async () => {
    const { withVideo, database } = setup();
    const { user, poster } = await withVideo();
    expect(await user.frame("f".repeat(64), 1000, 10)).toBe(404);
    expect(await user.frame(poster, "-1", 10)).toBe(400);
    expect(await user.frame(poster, 1000, 10, "a".repeat(64))).toBe(400);
    for (let index = 0; index < MAX_FRAMES_PER_VIDEO; index += 1) expect(await user.frame(poster, index, index)).toBe(204);
    expect(await user.frame(poster, 99, 99)).toBe(409);

    expect(await user.clip("f".repeat(64), mp4(1))).toBe(404);
    expect(await user.clip(poster, mp4(1), 61_001)).toBe(400);
    expect(await user.clip(poster, mp4(1), "")).toBe(400);
    expect(await user.clip(poster, mp4(1), 5000, "a".repeat(64))).toBe(400);
    expect(await user.clip(poster, mp4(1, MAX_CLIP_BYTES + 1))).toBe(413);
    const second = await user.poster(2);
    expect(await user.clip(second, mp4(2))).toBe(204);
    database.exec(`UPDATE video_clip SET size_bytes = ${MAX_CLIP_BYTES_PER_USER - 99}`);
    expect(await user.clip(poster, mp4(1))).toBe(507);
    expect(await user.clip(second, mp4(3))).toBe(204);
  });

  it("does not record a clip past the limit another upload reached meanwhile", async () => {
    const { withVideo, database, state, env, bucket, objects } = setup();
    const { user, poster } = await withVideo();
    const second = await user.poster(2);
    await user.clip(second, mp4(2));
    state.onPut = async () => { database.exec(`UPDATE video_clip SET size_bytes = ${MAX_CLIP_BYTES_PER_USER}`); };
    expect(await user.clip(poster, mp4(1))).toBe(507);
    expect(objects.size).toBe(4);
    await purgePhotoCleanup(env.DB, bucket);
    expect(objects.size).toBe(3);
    expect((await user.videos()).map((video: any) => video.poster)).toEqual([second]);
  });

  it("serves a clip whole and by range, to its owner only", async () => {
    const { withVideo, as } = setup();
    const { user, poster } = await withVideo();
    const bytes = new Uint8Array(100).map((_, index) => index);
    await user.clip(poster, bytes);
    const path = `/photos/vid/${poster}/clip/${sha256(bytes)}`;
    const whole = await user.request(path);
    expect([whole.status, whole.headers.get("Content-Type"), whole.headers.get("Accept-Ranges")]).toEqual([200, "video/mp4", "bytes"]);
    expect(new Uint8Array(await whole.arrayBuffer())).toEqual(bytes);
    const part = await user.request(path, { headers: { Range: "bytes=10-19" } });
    expect([part.status, part.headers.get("Content-Range"), part.headers.get("Content-Length")]).toEqual([206, "bytes 10-19/100", "10"]);
    expect(new Uint8Array(await part.arrayBuffer())).toEqual(bytes.slice(10, 20));
    expect((await user.request(path, { headers: { Range: "bytes=100-" } })).status).toBe(416);
    expect((await as("user-2").request(path)).status).toBe(404);
    expect((await as("user-2").request("/photos/vid/videos")).status).toBe(404);
  });

  it("parses byte ranges", () => {
    expect(parseRange(undefined, 100)).toBe("all");
    expect(parseRange("bytes=0-1", 100)).toEqual({ offset: 0, length: 2 });
    expect(parseRange("bytes=90-200", 100)).toEqual({ offset: 90, length: 10 });
    expect(parseRange("bytes=-5", 100)).toEqual({ offset: 95, length: 5 });
    expect(parseRange("bytes=0-1,5-6", 100)).toBe("all");
    expect(parseRange("bytes=5-2", 100)).toBe("all");
    expect(parseRange("bytes=100-", 100)).toBeNull();
  });
});

describe("removing video media", () => {
  const drops: Array<[string, (user: any) => Promise<Response>]> = [
    ["the poster leaves the record's list", (user) => user.json("/photos/vid", "PUT", { digests: [] })],
    ["the record is deleted", (user) => user.json("/events/batch", "POST", { deletions: [{ id: "vid", deletedAt: 20 }] })],
    ["everything is deleted", (user) => user.request("/data", { method: "DELETE" })],
  ];
  it.each(drops)("goes with the poster when %s", async (_, drop) => {
    const { withVideo, database, env, bucket, objects, state } = setup();
    state.clock = () => Date.now() - UNRECORDED_GRACE_MS;
    const { user, poster } = await withVideo();
    await user.frame(poster, 1000, 10);
    await user.clip(poster, mp4(1));
    const path = `/photos/vid/${poster}/clip/${sha256(mp4(1))}`;
    expect((await user.request(path)).status).toBe(200);
    expect((await drop(user)).ok).toBe(true);
    expect((await user.request(path)).status).toBe(404);
    expect(database.prepare("SELECT (SELECT COUNT(*) FROM video_frame) + (SELECT COUNT(*) FROM video_clip) AS count").get()).toEqual({ count: 0 });
    await purgePhotoCleanup(env.DB, bucket);
    expect([...objects.keys()]).toEqual([]);
  });

  it("keeps the media of a video that stays while another leaves the record", async () => {
    const { withVideo, env, bucket, objects, state } = setup();
    state.clock = () => Date.now() - UNRECORDED_GRACE_MS;
    const { user, poster } = await withVideo();
    const second = await user.poster(2);
    for (const video of [poster, second]) {
      await user.frame(video, 1000, 10);
      await user.clip(video, mp4(1));
    }
    await user.json("/photos/vid", "PUT", { digests: [second] });
    await purgePhotoCleanup(env.DB, bucket);
    expect([...objects.keys()].sort()).toEqual([
      `user-1/vid/${second}.jpg`,
      `user-1/vid/${second}/1000-${sha256(jpeg(10))}.jpg`,
      `user-1/vid/${second}/${sha256(mp4(1))}.mp4`,
    ].sort());
  });

  it("does not record an upload its record's deletion or the cleanup job overtook", async () => {
    const { withVideo, database, env, bucket, objects, state } = setup();
    const { user, poster } = await withVideo();
    state.onPut = async () => { database.exec(`INSERT OR REPLACE INTO photo_cleanup_lock VALUES ('user-1/vid/', ${Date.now() + CLEANUP_LOCK_MS})`); };
    expect(await user.clip(poster, mp4(1))).toBe(503);
    database.exec("DELETE FROM photo_cleanup_lock");
    state.onPut = async () => { database.exec("DELETE FROM photo_preview"); };
    expect(await user.clip(poster, mp4(1))).toBe(404);
    expect(await user.videos()).toEqual([]);
    database.exec("DELETE FROM photo_cleanup_lock");
    await purgePhotoCleanup(env.DB, bucket);
    expect([...objects.keys()].filter((key) => key.endsWith(".mp4"))).toEqual([]);
  });
});

describe("upload size", () => {
  it("lets only a clip past the general body limit", async () => {
    const env = { DB: d1(new DatabaseSync(":memory:")), APP_ENV: "development", CORS_ALLOWED_ORIGINS: "" } as never;
    const digest = "a".repeat(64);
    const put = async (path: string, size: number) => (await app.request(path, {
      method: "PUT", headers: { Authorization: "Bearer x", "Content-Type": "video/mp4", "Content-Length": String(size) }, body: "x",
    }, env)).status;
    expect(await put(`/api/v1/photos/vid/${digest}/clip/${digest}`, 3_000_000)).not.toBe(413);
    expect(await put(`/api/v1/photos/vid/${digest}/clip/${digest}`, MAX_CLIP_BYTES + 1)).toBe(413);
    expect(await put(`/api/v1/photos/vid/${digest}/frames/1/${digest}`, 3_000_000)).toBe(413);
  });
});
