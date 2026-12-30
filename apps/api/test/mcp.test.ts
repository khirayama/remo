/// <reference types="node" />
import { DatabaseSync } from "node:sqlite";
import { Hono } from "hono";
import { describe, expect, it } from "vitest";
import expected20261001 from "../../../shared/fixtures/timeline/remo-timeline-2026-10-01.expected.json";
import fixture20261001 from "../../../shared/fixtures/timeline/remo-timeline-2026-10-01.sample.json";
import { app } from "../src/index";
import fixture20261011 from "../../../shared/fixtures/timeline/remo-timeline-2026-10-11.sample.json";
import { apiTokenRoutes, MAX_API_TOKENS } from "../src/lib/api-tokens";
import type { AppContext } from "../src/lib/auth";
import { correctionRoutes, MAX_LIVE_CORRECTIONS } from "../src/lib/corrections";
import { lifeEventRoutes } from "../src/lib/life-events";
import { formatLocal, isValidDate, localDayStart, MAX_IMAGES_PER_CALL, MAX_PHOTO_RECORDS, MAX_RANGE_DAYS } from "../src/lib/mcp";
import { photoRoutes } from "../src/lib/photos";
import { videoRoutes } from "../src/lib/videos";
import { placeRoutes } from "../src/lib/places";
import { d1, migrate } from "./support/sqlite-d1";

function setup() {
  const database = new DatabaseSync(":memory:");
  migrate(database, "", "9999");
  database.exec("PRAGMA foreign_keys = ON");
  database.exec(`INSERT INTO "user" (id, name, email, created_at, updated_at)
    VALUES ('user-1', 'One', 'one@example.com', 0, 0), ('user-2', 'Two', 'two@example.com', 0, 0)`);
  const images = new Map<string, Uint8Array<ArrayBuffer>>();
  const bucket = {
    put: async (key: string, value: Uint8Array<ArrayBuffer>) => {
      images.set(key, value);
      return { key, uploaded: new Date() };
    },
    get: async (key: string) => {
      const value = images.get(key);
      return value ? { arrayBuffer: async () => value.slice().buffer } : null;
    },
    list: async ({ prefix = "" }: R2ListOptions) => ({
      objects: [...images.keys()].filter((key) => key.startsWith(prefix)).map((key) => ({ key, uploaded: new Date() })),
      truncated: false,
    }),
  } as unknown as R2Bucket;
  const env = { DB: d1(database), PHOTO_PREVIEWS: bucket, APP_ENV: "development", CORS_ALLOWED_ORIGINS: "" };
  const as = (userId: string) => {
    const routes = new Hono<AppContext>();
    routes.use("*", async (c, next) => {
      c.set("user", { id: userId, email: `${userId}@example.com`, name: userId });
      await next();
    });
    routes.route("/", lifeEventRoutes);
    routes.route("/", placeRoutes);
    routes.route("/", correctionRoutes);
    routes.route("/", apiTokenRoutes);
    routes.route("/", videoRoutes);
    routes.route("/", photoRoutes);
    const json = async (path: string, method: string, body?: unknown) => {
      const response = await routes.request(path, {
        method,
        ...(body === undefined ? {} : { headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) }),
      }, env);
      return { status: response.status, body: response.status === 204 ? null : await response.json() as any };
    };
    return {
      json,
      issueToken: async (name = "test", scope: "read" | "write" = "read") => (await json("/api-tokens", "POST", { name, scope })).body.data as { id: string; token: string },
      uploadImage: async (eventId: string, bytes: Uint8Array<ArrayBuffer>) => {
        const digest = Buffer.from(await crypto.subtle.digest("SHA-256", bytes)).toString("hex");
        const response = await routes.request(`/photos/${eventId}/${digest}`, { method: "PUT", headers: { "Content-Type": "image/jpeg" }, body: bytes }, env);
        expect(response.status).toBe(204);
        return digest;
      },
      uploadFrame: async (eventId: string, poster: string, positionMs: number, bytes: Uint8Array<ArrayBuffer>) => {
        const digest = Buffer.from(await crypto.subtle.digest("SHA-256", bytes)).toString("hex");
        const response = await routes.request(`/photos/${eventId}/${poster}/frames/${positionMs}/${digest}`, { method: "PUT", headers: { "Content-Type": "image/jpeg" }, body: bytes }, env);
        expect(response.status).toBe(204);
      },
      upload: async (events: Array<Record<string, unknown>>) => {
        for (let index = 0; index < events.length; index += 400) {
          const result = await json("/events/batch", "POST", { events: events.slice(index, index + 400) });
          expect(result.status).toBe(200);
        }
      },
    };
  };
  const mcp = async (token: string | undefined, method: string, params: unknown = {}) => {
    const response = await app.request("/api/mcp", {
      method: "POST",
      headers: {
        "Content-Type": "application/json",
        Accept: "application/json, text/event-stream",
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method, params }),
    }, env as never);
    const text = await response.text();
    const payload = text.startsWith("{")
      ? text
      : text.split("\n").filter((line) => line.startsWith("data:")).map((line) => line.slice(5)).join("");
    return { status: response.status, headers: response.headers, body: payload ? JSON.parse(payload) : null };
  };
  const callTool = async (token: string, name: string, args: Record<string, unknown> = {}) => {
    const { status, body } = await mcp(token, "tools/call", { name, arguments: args });
    expect(status).toBe(200);
    const result = body.result;
    return { content: result.content as any[], isError: result.isError === true, text: result.content[0].text as string, data: result.isError ? null : JSON.parse(result.content[0].text) };
  };
  return { as, mcp, callTool, database, images };
}

const uploadable = <T extends { startedAt: string; updatedAt: string }>(events: T[]) => events.map((event) => ({
  ...event,
  startedAt: Date.parse(event.startedAt),
  updatedAt: Date.parse(event.updatedAt),
}));
const fixtureEvents = uploadable(fixture20261001.events);

const READ_TOOLS = ["get_location_samples", "get_photo_images", "get_timeline", "get_video_frames", "list_corrections", "list_photos", "list_places", "list_stays", "suggest_corrections"];
const WRITE_TOOLS = ["add_place_anchor", "delete_correction", "delete_location_sample", "delete_photo_record", "delete_place", "exclude_location_samples", "join_stays", "mark_not_stay", "merge_places", "remove_photo_location", "remove_place_anchor", "restore_photo_location", "save_place", "set_photo_location"];

describe("local time helpers", () => {
  it("finds local midnight, including across a DST change", () => {
    expect(localDayStart("2026-10-01", "Asia/Tokyo")).toBe(Date.parse("2026-09-30T15:00:00Z"));
    expect(localDayStart("2026-03-08", "America/New_York")).toBe(Date.parse("2026-03-08T05:00:00Z"));
    expect(localDayStart("2026-03-09", "America/New_York")).toBe(Date.parse("2026-03-09T04:00:00Z"));
    expect(formatLocal(Date.parse("2026-09-30T20:30:03.323Z"), "Asia/Tokyo")).toBe("2026-10-01T05:30:03+09:00");
    expect(formatLocal(Date.parse("2026-03-09T12:00:00Z"), "America/New_York")).toBe("2026-03-09T08:00:00-04:00");
  });
});

describe("API tokens", () => {
  it("are listed without the plain token and limited per user", async () => {
    const { as } = setup();
    const user = as("user-1");
    const issued = await user.issueToken("  Claude  ");
    expect(issued.token).toMatch(/^rm_[A-Za-z0-9_-]{43}$/);
    const list = await user.json("/api-tokens", "GET");
    expect(list.body.data).toEqual([{
      id: issued.id,
      name: "Claude",
      scope: "read",
      createdAt: expect.any(Number),
      expiresAt: expect.any(Number),
    }]);
    expect(JSON.stringify(list.body)).not.toContain(issued.token);
    expect((await as("user-2").json("/api-tokens", "GET")).body.data).toEqual([]);

    expect((await user.json("/api-tokens", "POST", { name: "x".repeat(51) })).status).toBe(400);
    for (let index = 1; index < MAX_API_TOKENS; index += 1) await user.issueToken();
    expect((await user.json("/api-tokens", "POST", {})).status).toBe(409);
  });
});

describe("MCP endpoint", () => {
  it("rejects missing, malformed, unknown and revoked tokens", async () => {
    const { as, mcp, database } = setup();
    expect((await mcp(undefined, "tools/list")).status).toBe(401);
    expect((await mcp("not-a-token", "tools/list")).headers.get("WWW-Authenticate")).toBe("Bearer");
    expect((await mcp(`rm_${"a".repeat(43)}`, "tools/list")).status).toBe(401);

    const user = as("user-1");
    const issued = await user.issueToken();
    expect((await mcp(issued.token, "tools/list")).status).toBe(200);
    database.exec("UPDATE api_token SET expires_at = 0");
    expect((await mcp(issued.token, "tools/list")).status).toBe(401);
    database.exec(`UPDATE api_token SET expires_at = ${Date.now() + 60_000}`);
    expect((await mcp(issued.token, "tools/list")).status).toBe(200);
    // Another user cannot revoke it.
    await as("user-2").json(`/api-tokens/${issued.id}`, "DELETE");
    expect((await mcp(issued.token, "tools/list")).status).toBe(200);
    expect((await user.json(`/api-tokens/${issued.id}`, "DELETE")).status).toBe(204);
    expect((await mcp(issued.token, "tools/list")).status).toBe(401);
  });

  it("lists read-only tools", async () => {
    const { as, mcp } = setup();
    const { token } = await as("user-1").issueToken();
    const { body } = await mcp(token, "tools/list");
    const tools = body.result.tools as Array<{ name: string; annotations?: { readOnlyHint?: boolean } }>;
    expect(tools.map((tool) => tool.name).sort()).toEqual(READ_TOOLS);
    expect(tools.every((tool) => tool.annotations?.readOnlyHint === true)).toBe(true);
  });

  it("adds the write tools only for a token with the write scope", async () => {
    const { as, mcp } = setup();
    const user = as("user-1");
    expect((await user.json("/api-tokens", "POST", { name: "x", scope: "admin" })).status).toBe(400);
    const writer = (await user.json("/api-tokens", "POST", { name: "Claude", scope: "write" })).body.data as { token: string; scope: string };
    expect(writer.scope).toBe("write");
    const tools = (await mcp(writer.token, "tools/list")).body.result.tools as Array<{ name: string; annotations?: { readOnlyHint?: boolean; destructiveHint?: boolean } }>;
    expect(tools.map((tool) => tool.name).sort()).toEqual([...READ_TOOLS, ...WRITE_TOOLS].sort());
    expect(tools.filter((tool) => tool.annotations?.destructiveHint).map((tool) => tool.name).sort())
      .toEqual(["delete_correction", "delete_location_sample", "delete_photo_record", "delete_place", "merge_places", "remove_place_anchor"]);
  });

  it("returns the day's timeline the app shows, with named places", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    await user.upload(fixtureEvents);
    const firstStay = expected20261001.activities[0]!;
    await user.json("/places", "PUT", { places: [{ id: "home", name: "Home", latitude: firstStay.latitude, longitude: firstStay.longitude, updatedAt: 1 }] });
    const { token } = await user.issueToken();

    const { data } = await callTool(token, "get_timeline", { date: "2026-10-01", timeZone: "Asia/Tokyo" });
    expect(data.locationSamples).toBe(fixtureEvents.filter((event) => event.source === "location").length);
    expect(data.activities.map((activity: any) => ({
      kind: activity.kind,
      startedAt: Date.parse(activity.startedAt),
      endedAt: Date.parse(activity.endedAt),
    }))).toEqual(expected20261001.activities.map((activity) => ({
      kind: activity.kind,
      // Output times are rounded to the second.
      startedAt: Math.floor(activity.startedAt / 1000) * 1000,
      endedAt: Math.floor(activity.endedAt / 1000) * 1000,
    })));
    expect(data.activities[0]).toMatchObject({ kind: "stay", latitude: firstStay.latitude, longitude: firstStay.longitude, place: { id: "home", name: "Home" } });
    expect(data.activities[0].startedAt).toMatch(/\+09:00$/);
    const photos = fixtureEvents.filter((event) => event.source === "photo").reduce((total, event) => total + event.photoCount, 0);
    expect(data.activities.reduce((total: number, activity: any) => total + activity.photoCount + activity.videoCount, 0)).toBe(photos);

    // The same moments fall on another local day in another time zone.
    const utc = await callTool(token, "get_timeline", { date: "2026-10-01", timeZone: "UTC" });
    expect(utc.data.locationSamples).toBeLessThan(data.locationSamples);
  });

  it("lists stays over a range and filters them by place", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    await user.upload(fixtureEvents);
    const firstStay = expected20261001.activities[0]!;
    await user.json("/places", "PUT", { places: [{ id: "home", name: "Home", latitude: firstStay.latitude, longitude: firstStay.longitude, updatedAt: 1 }] });
    const { token } = await user.issueToken();

    const all = await callTool(token, "list_stays", { from: "2026-09-30", to: "2026-10-02", timeZone: "Asia/Tokyo" });
    expect(all.data.days.map((day: any) => [day.date, day.recorded])).toEqual([["2026-09-30", false], ["2026-10-01", true], ["2026-10-02", false]]);
    const stayCount = expected20261001.activities.filter((activity) => activity.kind === "stay").length;
    expect(all.data.days[1].stays).toHaveLength(stayCount);

    const home = await callTool(token, "list_stays", { from: "2026-10-01", to: "2026-10-01", timeZone: "Asia/Tokyo", placeId: "home" });
    expect(home.data.place).toEqual({ id: "home", name: "Home" });
    expect(home.data.days[0].stays.length).toBeGreaterThan(0);
    expect(home.data.days[0].stays.every((stay: any) => stay.place?.id === "home")).toBe(true);

    expect((await callTool(token, "list_stays", { from: "2026-10-01", to: "2026-11-30", timeZone: "Asia/Tokyo" })).text)
      .toContain(`${MAX_RANGE_DAYS} days`);
    expect((await callTool(token, "list_stays", { from: "2026-10-01", to: "2026-10-01", timeZone: "Asia/Tokyo", placeId: "nope" })).isError).toBe(true);
    expect((await callTool(token, "get_timeline", { date: "2026-02-30", timeZone: "Asia/Tokyo" })).isError).toBe(true);
    expect((await callTool(token, "get_timeline", { date: "2026-10-01", timeZone: "Mars/Olympus" })).isError).toBe(true);
    // The last day of 9999 exists but adding a day to it breaks date formatting.
    expect(isValidDate("9999-12-31")).toBe(false);
    expect((await callTool(token, "get_timeline", { date: "9999-12-31", timeZone: "Asia/Tokyo" })).isError).toBe(true);
  });

  it("only reads the token owner's backup", async () => {
    const { as, callTool } = setup();
    await as("user-1").upload(fixtureEvents);
    await as("user-1").json("/places", "PUT", { places: [{ id: "home", name: "Home", latitude: 35.6813, longitude: 139.7591, updatedAt: 1 }] });
    const { token } = await as("user-2").issueToken();
    const { data } = await callTool(token, "get_timeline", { date: "2026-10-01", timeZone: "Asia/Tokyo" });
    expect(data).toMatchObject({ locationSamples: 0, photoRecords: 0, activities: [] });
    expect((await callTool(token, "list_places")).data).toEqual({ places: [] });
  });
});

describe("MCP photos", () => {
  const range = { from: "2026-10-01", to: "2026-10-01", timeZone: "Asia/Tokyo" };
  const photoId = "2026-10-01-0152";
  // Larger than one base64 part, with every byte value in it.
  const jpeg = (seed: number) => {
    const bytes = new Uint8Array(70_000).map((_, index) => (index * 7 + seed) % 256);
    bytes.set([0xff, 0xd8, 0xff]);
    return bytes;
  };

  it("lists photo records and returns their images in pages", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    await user.upload(fixtureEvents);
    const uploaded = new Map<string, string>();
    for (let seed = 0; seed <= MAX_IMAGES_PER_CALL; seed += 1) {
      const bytes = jpeg(seed);
      uploaded.set(await user.uploadImage(photoId, bytes), Buffer.from(bytes).toString("base64"));
    }
    const { token } = await user.issueToken();

    const { data } = await callTool(token, "list_photos", range);
    const records = fixtureEvents.filter((event) => event.source === "photo").sort((first, second) => first.startedAt - second.startedAt);
    expect(data.photos.map((photo: any) => photo.photoId)).toEqual(records.map((event) => event.id));
    expect(data.photos[0]).toEqual({
      photoId, at: "2026-10-01T06:50:00+09:00", mediaType: "photo", count: 2, latitude: 35.6812, longitude: 139.7671, locationSource: "exif", imageCount: uploaded.size,
    });
    expect(data.nextOffset).toBeUndefined();

    const first = await callTool(token, "get_photo_images", { photoId, timeZone: "Asia/Tokyo" });
    expect(first.data).toMatchObject({ photoId, imageCount: uploaded.size, returnedImages: MAX_IMAGES_PER_CALL, nextOffset: MAX_IMAGES_PER_CALL });
    const second = await callTool(token, "get_photo_images", { photoId, timeZone: "Asia/Tokyo", offset: first.data.nextOffset });
    expect(second.data.returnedImages).toBe(1);
    expect(second.data.nextOffset).toBeUndefined();
    const returned = [...first.content.slice(1), ...second.content.slice(1)];
    expect(returned.every((item) => item.type === "image" && item.mimeType === "image/jpeg")).toBe(true);
    expect(returned.map((item) => item.data).sort()).toEqual([...uploaded.values()].sort());
  });

  it("pages through more records than one call returns", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    const start = Date.parse("2026-10-01T00:00:00Z");
    await user.upload(Array.from({ length: MAX_PHOTO_RECORDS + 1 }, (_, index) => ({
      id: `p${index}`, startedAt: start + index * 1000, source: "photo", photoCount: 1, updatedAt: 1,
    })));
    const { token } = await user.issueToken();
    const first = await callTool(token, "list_photos", range);
    expect(first.data.photos).toHaveLength(MAX_PHOTO_RECORDS);
    expect(first.data.photos[0]).toMatchObject({ latitude: null, longitude: null, imageCount: 0 });
    const rest = await callTool(token, "list_photos", { ...range, offset: first.data.nextOffset });
    expect(rest.data.photos.map((photo: any) => photo.photoId)).toEqual([`p${MAX_PHOTO_RECORDS}`]);
    expect(rest.data.nextOffset).toBeUndefined();
  });

  it("returns the still frames of each video with their positions", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    await user.upload([{ id: "vid", startedAt: Date.parse("2026-10-01T03:00:00Z"), source: "photo", mediaType: "video", photoCount: 2, updatedAt: 1 }]);
    const posters = [await user.uploadImage("vid", jpeg(1)), await user.uploadImage("vid", jpeg(2))].sort();
    for (const position of [7000, 1000, 5000, 3000]) await user.uploadFrame("vid", posters[0]!, position, jpeg(10 + position / 1000));
    await user.uploadFrame("vid", posters[1]!, 1500, jpeg(20));
    const { token } = await user.issueToken();

    expect((await callTool(token, "list_photos", range)).data.photos).toEqual([
      expect.objectContaining({ photoId: "vid", mediaType: "video", imageCount: 2, frameCount: 5 }),
    ]);
    const first = await callTool(token, "get_video_frames", { photoId: "vid", timeZone: "Asia/Tokyo" });
    expect(first.data.frames).toEqual([1, 3, 5, 7].map((atSeconds) => ({ video: 0, atSeconds })));
    expect(first.content.slice(1).map((item) => item.data)).toEqual([11, 13, 15, 17].map((seed) => Buffer.from(jpeg(seed)).toString("base64")));
    const second = await callTool(token, "get_video_frames", { photoId: "vid", timeZone: "Asia/Tokyo", offset: first.data.nextOffset });
    expect(second.data).toMatchObject({ frameCount: 5, frames: [{ video: 1, atSeconds: 1.5 }] });
    expect(second.data.nextOffset).toBeUndefined();
    const other = await as("user-2").issueToken();
    expect((await callTool(other.token, "get_video_frames", { photoId: "vid", timeZone: "Asia/Tokyo" })).isError).toBe(true);
  });

  it("does not return another user's, a deleted record's or a missing image", async () => {
    const { as, callTool, images } = setup();
    const user = as("user-1");
    await user.upload(fixtureEvents);
    await user.uploadImage(photoId, jpeg(1));
    const { token } = await user.issueToken();
    const other = await as("user-2").issueToken();
    const get = (as: string) => callTool(as, "get_photo_images", { photoId, timeZone: "Asia/Tokyo" });

    expect((await get(other.token)).isError).toBe(true);
    expect((await callTool(other.token, "list_photos", range)).data.photos).toEqual([]);
    // A location record is not a photo record.
    expect((await callTool(token, "get_photo_images", { photoId: "2026-10-01-0052", timeZone: "Asia/Tokyo" })).isError).toBe(true);

    images.clear();
    const missing = await get(token);
    expect(missing.data).toMatchObject({ imageCount: 1, returnedImages: 0 });
    expect(missing.content).toHaveLength(1);

    await user.json("/events/batch", "POST", { events: [], deletions: [{ id: photoId, deletedAt: Date.now() }] });
    expect((await get(token)).isError).toBe(true);
    expect((await callTool(token, "list_photos", range)).data.photos.map((photo: any) => photo.photoId)).not.toContain(photoId);
  });
});

describe("places", () => {
  it("keeps the radius and anchors an older client does not send, and erases them on deletion", async () => {
    const { as } = setup();
    const user = as("user-1");
    const anchors = [{ latitude: 35.6913, longitude: 139.7791, radiusMeters: 60 }];
    await user.json("/places", "PUT", { places: [{ id: "home", name: "Home", latitude: 35.6813, longitude: 139.7591, radiusMeters: 1000, anchors, updatedAt: 1 }] });
    expect((await user.json("/places", "GET")).body.data).toEqual([
      { id: "home", name: "Home", latitude: 35.6813, longitude: 139.7591, radiusMeters: 500, anchors, updatedAt: 1, deleted: false },
    ]);
    // An app without anchors renames the place.
    await user.json("/places", "PUT", { places: [{ id: "home", name: "House", latitude: 35.6813, longitude: 139.7591, updatedAt: 2 }] });
    expect((await user.json("/places", "GET")).body.data[0]).toMatchObject({ name: "House", radiusMeters: 500, anchors });
    // An older write loses.
    await user.json("/places", "PUT", { places: [{ id: "home", name: "Old", latitude: 35.6813, longitude: 139.7591, anchors: [], updatedAt: 1 }] });
    expect((await user.json("/places", "GET")).body.data[0]).toMatchObject({ name: "House", anchors });

    await user.json("/places", "PUT", { places: [{ id: "home", name: "", latitude: 35.6813, longitude: 139.7591, deleted: true, mergedInto: "office", updatedAt: 3 }] });
    expect((await user.json("/places", "GET")).body.data).toEqual([
      { id: "home", name: "", latitude: 0, longitude: 0, mergedInto: "office", updatedAt: 3, deleted: true },
    ]);
  });
});

describe("MCP rate limiting", () => {
  it("limits unauthenticated attempts per address in a namespace of their own", async () => {
    const { database } = setup();
    const seen: string[] = [];
    const limiter = (name: string, success: boolean) => ({
      limit: async ({ key }: { key: string }) => { seen.push(`${name}:${key}`); return { success }; },
    });
    const request = (bindings: Record<string, unknown>) => app.request("/api/mcp", {
      method: "POST",
      headers: { "Content-Type": "application/json", "CF-Connecting-IP": "203.0.113.7" },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list" }),
    }, { DB: d1(database), APP_ENV: "development", ...bindings } as never);

    const limited = await request({ API_RATE_LIMITER: limiter("api", true), MCP_AUTH_RATE_LIMITER: limiter("mcp", false) });
    expect(limited.status).toBe(429);
    expect(seen).toEqual(["mcp:mcp-auth:203.0.113.7"]);

    seen.length = 0;
    expect((await request({ API_RATE_LIMITER: limiter("api", true), MCP_AUTH_RATE_LIMITER: limiter("mcp", true) })).status).toBe(401);
    // The shared per-user write budget is not spent on unauthenticated requests.
    expect(seen).toEqual(["mcp:mcp-auth:203.0.113.7"]);

    // Production without the binding fails closed.
    expect((await request({ APP_ENV: "production", API_RATE_LIMITER: limiter("api", true) })).status).toBe(503);
  });
});

describe("corrections", () => {
  const correction = (id: string, extra: Record<string, unknown> = {}) => ({
    id, kind: "join_stay", startedAt: 1_000, endedAt: 2_000, createdAt: 5, ...extra,
  });

  it("are created once, only ever deleted, and downloaded after a cursor", async () => {
    const { as } = setup();
    const user = as("user-1");
    const first = await user.json("/corrections", "PUT", { corrections: [
      correction("a"),
      correction("b", { kind: "exclude" }),
      correction("too-long", { endedAt: 1_000 + 25 * 60 * 60 * 1000 }),
      correction("bad-kind", { kind: "rename" }),
      correction("a", { source: "mcp" }),
    ] });
    expect(first.body.data.accepted).toBe(2);
    // Invalid items are reported in the /events/batch shape instead of dropped silently.
    expect(first.body.data.rejected).toEqual([
      { kind: "correction", index: 2, id: "too-long", message: expect.any(String) },
      { kind: "correction", index: 3, id: "bad-kind", message: expect.any(String) },
    ]);
    const onlyInvalid = await user.json("/corrections", "PUT", { corrections: [null, { id: 3 }] });
    expect(onlyInvalid.body.data).toEqual({ accepted: 0, rejected: [
      { kind: "correction", index: 0, id: null, message: "must be an object" },
      { kind: "correction", index: 1, id: null, message: expect.any(String) },
    ] });
    const all = await user.json("/corrections?after=0", "GET");
    expect(all.body.data.hasMore).toBe(false);
    expect(all.body.data.corrections).toEqual([
      { id: "a", kind: "join_stay", startedAt: 1_000, endedAt: 2_000, createdAt: 5, source: "app", deleted: false },
      { id: "b", kind: "exclude", startedAt: 1_000, endedAt: 2_000, createdAt: 5, source: "app", deleted: false },
    ]);
    const cursor = all.body.data.cursor as number;
    expect((await user.json(`/corrections?after=${cursor}`, "GET")).body.data).toEqual({ corrections: [], cursor, hasMore: false });

    // Sending a correction again changes nothing; deleting it is the only change.
    await user.json("/corrections", "PUT", { corrections: [correction("a", { kind: "not_stay", startedAt: 0 })] });
    expect((await user.json(`/corrections?after=${cursor}`, "GET")).body.data.corrections).toEqual([]);
    await user.json("/corrections", "PUT", { corrections: [correction("a", { deleted: true })] });
    const changed = await user.json(`/corrections?after=${cursor}`, "GET");
    expect(changed.body.data.corrections).toEqual([{ ...all.body.data.corrections[0], deleted: true }]);
    await user.json("/corrections", "PUT", { corrections: [correction("a")] });
    expect((await user.json(`/corrections?after=${changed.body.data.cursor}`, "GET")).body.data.corrections).toEqual([]);

    expect((await as("user-2").json("/corrections?after=0", "GET")).body.data.corrections).toEqual([]);
    expect((await user.json("/corrections?after=-1", "GET")).status).toBe(400);
    expect((await user.json("/corrections", "PUT", { corrections: [] })).status).toBe(400);

    expect((await user.json("/data", "DELETE")).status).toBe(204);
    expect((await user.json("/corrections?after=0", "GET")).body.data.corrections).toEqual([]);
  });

  it("accepts resends and same-batch deletions at the correction limit", async () => {
    const { as, database } = setup();
    database.exec(`WITH RECURSIVE n(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM n WHERE i < ${MAX_LIVE_CORRECTIONS - 1})
      INSERT INTO timeline_correction (user_id, id, kind, started_at, ended_at, created_at, source, deleted_at, updated_at)
      SELECT 'user-1', 'c' || i, 'exclude', 0, 1_000, 0, 'app', NULL, 1 FROM n`);
    const user = as("user-1");
    // A resend of a stored live correction creates nothing.
    expect((await user.json("/corrections", "PUT", { corrections: [correction("c0")] })).status).toBe(200);
    // At the cap, deleting one and adding one in one batch still fits.
    expect((await user.json("/corrections", "PUT", { corrections: [correction("c1", { deleted: true }), correction("new")] })).status).toBe(200);
    // The account is full again, so another new correction does not.
    expect((await user.json("/corrections", "PUT", { corrections: [correction("new2")] })).status).toBe(507);
  });

  it("pages through many corrections", async () => {
    const { as } = setup();
    const user = as("user-1");
    for (let batch = 0; batch < 6; batch += 1) {
      await user.json("/corrections", "PUT", { corrections: Array.from({ length: 200 }, (_, index) => correction(`c${batch}-${index}`)) });
    }
    let after = 0;
    const seen = new Set<string>();
    for (let page = 0; page < 3; page += 1) {
      const { data } = (await user.json(`/corrections?after=${after}`, "GET")).body;
      data.corrections.forEach((item: { id: string }) => seen.add(item.id));
      after = data.cursor;
      if (!data.hasMore) break;
    }
    expect(seen.size).toBe(1_200);
  });
});

describe("MCP corrections and places", () => {
  const events1011 = uploadable(fixture20261011.events);
  const stays = (day: any) => day.activities.filter((activity: any) => activity.kind === "stay");

  it("cannot write with a read token", async () => {
    const { as, mcp } = setup();
    const user = as("user-1");
    const { token } = await user.issueToken();
    const { body } = await mcp(token, "tools/call", { name: "join_stays", arguments: { startedAt: "2026-10-11T12:30:00+09:00", endedAt: "2026-10-11T13:11:00+09:00", timeZone: "Asia/Tokyo" } });
    expect(body.error ?? body.result?.isError).toBeTruthy();
    expect((await user.json("/corrections?after=0", "GET")).body.data.corrections).toEqual([]);
  });

  it("suggests, applies and undoes corrections the apps see", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    await user.upload(events1011);
    const { token } = await user.issueToken("Claude", "write");
    const before = await callTool(token, "get_timeline", { date: "2026-10-11", timeZone: "Asia/Tokyo" });
    expect(stays(before.data)).toHaveLength(5);

    const suggested = await callTool(token, "suggest_corrections", { from: "2026-10-11", to: "2026-10-11", timeZone: "Asia/Tokyo" });
    const join = suggested.data.days[0].suggestions.find((suggestion: any) => suggestion.kind === "join_stay");
    expect(join).toMatchObject({ startedAt: stays(before.data)[0].startedAt, endedAt: stays(before.data)[1].endedAt });

    const joined = await callTool(token, "join_stays", { startedAt: join.startedAt, endedAt: join.endedAt, timeZone: "Asia/Tokyo" });
    expect(joined.data.correction).toMatchObject({ kind: "join_stay", createdBy: "ai" });
    expect(stays(joined.data.days[0])).toHaveLength(4);
    expect(stays(joined.data.days[0])[0]).toMatchObject({ startedAt: join.startedAt, endedAt: join.endedAt, corrected: true });
    expect(joined.data.days[0].corrections).toHaveLength(1);

    // The apps download the correction like their own.
    const synced = (await user.json("/corrections?after=0", "GET")).body.data.corrections;
    expect(synced).toEqual([expect.objectContaining({ kind: "join_stay", source: "mcp", deleted: false })]);

    const listed = await callTool(token, "list_corrections", { from: "2026-10-11", to: "2026-10-11", timeZone: "Asia/Tokyo" });
    expect(listed.data.corrections.map((item: any) => item.id)).toEqual([joined.data.correction.id]);
    const stayList = await callTool(token, "list_stays", { from: "2026-10-11", to: "2026-10-11", timeZone: "Asia/Tokyo" });
    expect(stayList.data.days[0].stays).toHaveLength(4);

    const notStay = await callTool(token, "mark_not_stay", { startedAt: stays(joined.data.days[0])[1].startedAt, endedAt: stays(joined.data.days[0])[1].endedAt, timeZone: "Asia/Tokyo" });
    expect(stays(notStay.data.days[0])).toHaveLength(3);

    const undone = await callTool(token, "delete_correction", { correctionId: joined.data.correction.id, timeZone: "Asia/Tokyo" });
    expect(stays(undone.data.days[0])).toHaveLength(4);
    expect((await user.json("/corrections?after=0", "GET")).body.data.corrections.find((item: any) => item.id === joined.data.correction.id).deleted).toBe(true);
    expect((await callTool(token, "delete_correction", { correctionId: "nope", timeZone: "Asia/Tokyo" })).isError).toBe(true);
    expect((await callTool(token, "join_stays", { startedAt: "2026-10-11T00:00:00+09:00", endedAt: "2026-10-12T01:00:00+09:00", timeZone: "Asia/Tokyo" })).isError).toBe(true);
    expect((await callTool(token, "join_stays", { startedAt: "2026-10-11 12:00", endedAt: "2026-10-11T13:00:00+09:00", timeZone: "Asia/Tokyo" })).isError).toBe(true);
  });

  it("reports what the device clock said for a corrected location sample", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    const startedAt = Date.parse("2026-10-11T13:00:00+09:00");
    const sample = { latitude: 35.6, longitude: 139.7, source: "location", updatedAt: startedAt };
    await user.upload([
      { ...sample, id: "corrected", startedAt, deviceStartedAt: startedAt - 3_600_000 },
      { ...sample, id: "plain", startedAt: startedAt + 60_000 },
    ]);
    const { token } = await user.issueToken();
    const result = await callTool(token, "get_location_samples", { startedAt: "2026-10-11T12:59:00+09:00", endedAt: "2026-10-11T13:05:00+09:00", timeZone: "Asia/Tokyo" });
    expect(result.data.samples[0]).toMatchObject({ at: "2026-10-11T13:00:00+09:00", deviceStartedAt: "2026-10-11T12:00:00+09:00" });
    expect(result.data.samples[1]).not.toHaveProperty("deviceStartedAt");
  });

  it("excludes location fixes and shows them as excluded", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    await user.upload(events1011);
    const { token } = await user.issueToken("Claude", "write");
    const window = { startedAt: "2026-10-11T13:15:00+09:00", endedAt: "2026-10-11T13:18:00+09:00", timeZone: "Asia/Tokyo" };
    const samples = await callTool(token, "get_location_samples", window);
    expect(samples.data.samples.length).toBeGreaterThan(5);
    expect(samples.data.samples.every((sample: any) => !sample.excluded)).toBe(true);
    await callTool(token, "exclude_location_samples", window);
    const after = await callTool(token, "get_location_samples", window);
    expect(after.data.samples.every((sample: any) => sample.excluded)).toBe(true);

    expect((await callTool(token, "get_location_samples", { ...window, endedAt: "2026-10-11T17:00:00+09:00" })).isError).toBe(true);
    expect((await callTool(token, "get_location_samples", { startedAt: "2026-10-11T23:00:00+09:00", endedAt: "2026-10-12T00:30:00+09:00", timeZone: "Asia/Tokyo" })).isError).toBe(true);
  });

  it("stores no correction outside the years the timeline covers", async () => {
    const { as, callTool } = setup();
    const { token } = await as("user-1").issueToken("Claude", "write");
    for (const day of ["1969-12-30", "2101-01-01", "9999-12-31"]) {
      const range = { startedAt: `${day}T00:00:00Z`, endedAt: `${day}T00:00:00Z`, timeZone: "Asia/Tokyo" };
      expect((await callTool(token, "exclude_location_samples", range)).isError).toBe(true);
    }
    const listed = await callTool(token, "list_corrections", { from: "1970-01-01", to: "1970-01-02", timeZone: "Asia/Tokyo" });
    expect(listed.data.corrections).toEqual([]);
  });

  it("names, extends, merges and deletes places", async () => {
    const { as, callTool } = setup();
    const user = as("user-1");
    await user.upload(events1011);
    const { token } = await user.issueToken("Claude", "write");
    const day = (await callTool(token, "get_timeline", { date: "2026-10-11", timeZone: "Asia/Tokyo" })).data;
    const [home, nearby] = stays(day);

    const created = await callTool(token, "save_place", { name: "自宅", latitude: home.latitude, longitude: home.longitude });
    const homeId = created.data.place.id as string;
    expect(created.data.place).toMatchObject({ name: "自宅", radiusMeters: 100, anchors: [] });
    expect((await callTool(token, "save_place", { name: "x" })).isError).toBe(true);
    const other = await callTool(token, "save_place", { name: "近所", latitude: nearby.latitude, longitude: nearby.longitude, radiusMeters: 50 });

    const merged = await callTool(token, "merge_places", { targetPlaceId: homeId, sourcePlaceIds: [other.data.place.id] });
    expect(merged.data.place.anchors).toEqual([{ index: 0, latitude: nearby.latitude, longitude: nearby.longitude, radiusMeters: 50 }]);
    const places = (await callTool(token, "list_places")).data.places;
    expect(places.map((place: any) => place.name)).toEqual(["自宅"]);
    // The merged place's id still finds its stays, now at the place it went into.
    const byOldId = await callTool(token, "list_stays", { from: "2026-10-11", to: "2026-10-11", timeZone: "Asia/Tokyo", placeId: other.data.place.id });
    expect(byOldId.data.place).toEqual({ id: homeId, name: "自宅" });
    expect(byOldId.data.days[0].stays.length).toBeGreaterThanOrEqual(3);
    // The apps receive the merge.
    const synced = (await user.json("/places", "GET")).body.data;
    expect(synced.find((place: any) => place.id === other.data.place.id)).toMatchObject({ deleted: true, mergedInto: homeId });

    const removed = await callTool(token, "remove_place_anchor", { placeId: homeId, anchorIndex: 0 });
    expect(removed.data.place.anchors).toEqual([]);
    expect((await callTool(token, "remove_place_anchor", { placeId: homeId, anchorIndex: 0 })).isError).toBe(true);
    const anchored = await callTool(token, "add_place_anchor", { placeId: homeId, latitude: nearby.latitude, longitude: nearby.longitude, radiusMeters: 80 });
    expect(anchored.data.place.anchors).toHaveLength(1);

    // Tool calls sent together each keep their own anchor.
    const parallel = await Promise.all([1, 2, 3, 4, 5].map((step) =>
      callTool(token, "add_place_anchor", { placeId: homeId, latitude: 35 + step, longitude: 139, radiusMeters: 80 })));
    expect(parallel.every((result) => !result.isError)).toBe(true);
    const stored = (await callTool(token, "list_places")).data.places[0].anchors as Array<{ latitude: number }>;
    expect(stored.map((anchor) => anchor.latitude).sort()).toEqual([nearby.latitude, 36, 37, 38, 39, 40].sort());

    await callTool(token, "delete_place", { placeId: homeId });
    expect((await callTool(token, "list_places")).data.places).toEqual([]);
    expect(stays((await callTool(token, "get_timeline", { date: "2026-10-11", timeZone: "Asia/Tokyo" })).data).every((stay: any) => stay.place === null)).toBe(true);
  });
});

describe("MCP record edits", () => {
  const timeZone = "Asia/Tokyo";
  const at = Date.parse("2026-10-11T13:00:00+09:00");
  const photo = { id: "photo-1", startedAt: at, latitude: 35, longitude: 139, source: "photo", mediaType: "photo", photoCount: 2, updatedAt: at };
  const fix = (id: string, minutes: number, latitude: number) =>
    ({ id, startedAt: at + minutes * 60_000, latitude, longitude: 139.7, source: "location", updatedAt: at });

  const writer = async () => {
    const context = setup();
    const user = context.as("user-1");
    const { token } = await user.issueToken("Claude", "write");
    const head = async () => (await user.json("/events", "GET")).body.meta.cursor as string;
    const since = async (cursor: string) => (await user.json(`/events?cursor=${encodeURIComponent(cursor)}`, "GET")).body;
    return { ...context, user, head, since, call: (name: string, args: Record<string, unknown>) => context.callTool(token, name, { timeZone, ...args }) };
  };

  it("tells a client with a read token how the user can allow editing", async () => {
    const { as, mcp } = setup();
    const user = as("user-1");
    const initialize = async (scope: "read" | "write") => (await mcp((await user.issueToken("x", scope)).token, "initialize", {
      protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" },
    })).body.result.instructions as string;
    expect(await initialize("read")).toContain("記録の編集を許可");
    expect(await initialize("write")).not.toContain("read-only");
    expect(await initialize("write")).toContain("save_place");
  });

  it("changes a photo's location, keeps its own one and restores it", async () => {
    const { user, call, head, since } = await writer();
    // The device clock runs ahead: the edit still has to win on that device.
    const updatedAt = Date.now() + 60_000;
    await user.upload([{ ...photo, updatedAt }]);
    const cursor = await head();

    const moved = await call("set_photo_location", { photoId: "photo-1", latitude: 35.5, longitude: 139.5 });
    expect(moved.data.photo).toMatchObject({ latitude: 35.5, longitude: 139.5, locationSource: "manual", originalLatitude: 35, originalLongitude: 139, count: 2 });
    const [synced] = (await since(cursor)).data;
    expect(synced).toMatchObject({ id: "photo-1", latitude: 35.5, locationSource: "manual", originalLatitude: 35, photoLocationAutoPlacementDisabled: false, photoCount: 2 });
    expect(synced.updatedAt).toBeGreaterThan(updatedAt);

    // A second change keeps the first coordinate, not the one in between.
    await call("set_photo_location", { photoId: "photo-1", latitude: 36, longitude: 140 });
    const removed = await call("remove_photo_location", { photoId: "photo-1" });
    expect(removed.data.photo).toMatchObject({ latitude: null, longitude: null, locationSource: "removed", originalLatitude: 35 });
    const restored = await call("restore_photo_location", { photoId: "photo-1" });
    expect(restored.data.photo).toMatchObject({ latitude: 35, longitude: 139, locationSource: "exif" });
    // As in the apps, a restored photo is not placed from the location log again.
    expect((await since(cursor)).data[0].photoLocationAutoPlacementDisabled).toBe(true);
  });

  it("takes a photo's location from the location log, without excluded fixes", async () => {
    const { user, call } = await writer();
    await user.upload([{ ...photo, latitude: null, longitude: null }, { ...photo, id: "alone", startedAt: at + 5 * 3_600_000 }]);
    expect((await call("set_photo_location", { photoId: "photo-1" })).isError).toBe(true);
    await user.upload([fix("before", -2, 35.6), fix("after", 2, 35.602), fix("later", 10, 35.7)]);
    const placed = await call("set_photo_location", { photoId: "photo-1" });
    expect(placed.data.photo).toMatchObject({ latitude: 35.601, longitude: 139.7, locationSource: "inferred" });
    // It came without a location, so there is none to go back to.
    expect((await call("restore_photo_location", { photoId: "photo-1" })).isError).toBe(true);
    expect((await call("set_photo_location", { photoId: "alone" })).isError).toBe(true);

    await call("exclude_location_samples", { startedAt: "2026-10-11T13:02:00+09:00", endedAt: "2026-10-11T13:10:00+09:00" });
    expect((await call("set_photo_location", { photoId: "photo-1" })).data.photo.latitude).toBe(35.6);
  });

  it("refuses incomplete locations and records it cannot find", async () => {
    const { as, user, call } = await writer();
    await user.upload([photo, fix("fix-1", 0, 35.6)]);
    await as("user-2").upload([{ ...photo, id: "theirs" }, fix("their-fix", 0, 35.6)]);
    expect((await call("set_photo_location", { photoId: "photo-1", latitude: 35 })).isError).toBe(true);
    expect((await call("set_photo_location", { photoId: "photo-1", latitude: 0, longitude: 0 })).isError).toBe(true);
    expect((await call("restore_photo_location", { photoId: "photo-1" })).isError).toBe(true);
    for (const photoId of ["theirs", "fix-1", "nope"]) {
      expect((await call("set_photo_location", { photoId, latitude: 1, longitude: 1 })).isError).toBe(true);
      expect((await call("remove_photo_location", { photoId })).isError).toBe(true);
      expect((await call("delete_photo_record", { photoId })).isError).toBe(true);
    }
    for (const sampleId of ["their-fix", "photo-1", "nope"]) expect((await call("delete_location_sample", { sampleId })).isError).toBe(true);
    expect((await as("user-2").json("/events", "GET")).body.data).toHaveLength(2);
    expect((await user.json("/events", "GET")).body.data).toHaveLength(2);
  });

  it("deletes a photo record with its previews on every device", async () => {
    const { user, call, head, since, database } = await writer();
    const updatedAt = Date.now() + 60_000;
    await user.upload([{ ...photo, updatedAt }, { ...photo, id: "kept" }]);
    await user.uploadImage("photo-1", new Uint8Array([0xff, 0xd8, 0xff, 1]));
    const cursor = await head();
    expect((await call("delete_photo_record", { photoId: "photo-1" })).data.deleted.photoId).toBe("photo-1");
    const { deletions } = (await since(cursor)).meta;
    expect(deletions).toEqual([{ id: "photo-1", deletedAt: expect.any(Number) }]);
    // Not older than the copy on the device, which would then keep it.
    expect(deletions[0].deletedAt).toBeGreaterThanOrEqual(updatedAt);
    const photos = await call("list_photos", { from: "2026-10-11", to: "2026-10-11" });
    expect(photos.data.photos.map((item: any) => item.photoId)).toEqual(["kept"]);
    expect(database.prepare("SELECT COUNT(*) AS count FROM photo_preview").get()).toEqual({ count: 0 });
    expect(database.prepare("SELECT prefix FROM photo_cleanup").all()).toEqual([{ prefix: "user-1/photo-1/" }]);
    expect((await call("delete_photo_record", { photoId: "photo-1" })).isError).toBe(true);
  });

  it("deletes one location fix on every device", async () => {
    const { user, call, callTool, head, since } = await writer();
    await user.upload([fix("fix-1", 0, 35.6), fix("fix-2", 1, 35.6)]);
    const cursor = await head();
    const window = { startedAt: "2026-10-11T12:59:00+09:00", endedAt: "2026-10-11T13:05:00+09:00" };
    const samples = (await call("get_location_samples", window)).data.samples;
    expect(samples.map((sample: any) => sample.sampleId)).toEqual(["fix-1", "fix-2"]);
    const reader = await user.issueToken();
    expect((await callTool(reader.token, "get_location_samples", { ...window, timeZone })).data.samples[0]).not.toHaveProperty("sampleId");

    const deleted = await call("delete_location_sample", { sampleId: "fix-1" });
    expect(deleted.data).toMatchObject({ deleted: { sampleId: "fix-1", at: "2026-10-11T13:00:00+09:00" }, days: [{ date: "2026-10-11", locationSamples: 1 }] });
    expect((await since(cursor)).meta.deletedIds).toEqual(["fix-1"]);
    expect((await call("delete_location_sample", { sampleId: "fix-1" })).isError).toBe(true);
  });
});
