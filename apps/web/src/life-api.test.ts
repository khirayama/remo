import "fake-indexeddb/auto";
import { afterEach, describe, expect, it, vi } from "vitest";
import { synchronizeEvents } from "./life-api";
import { clearEvents, replaceRecords, type Correction, type LifeEvent, type Place } from "./life-log";
import { countDirtyEvents, countEvents, loadCorrections, loadDirtyCorrections, loadEvent, loadDirtyPlaces, loadStoredPlaces, loadSyncState, putLocalCorrections, putLocalEvents, putLocalPlace, updateSyncState } from "./timeline-db";

const USER = "user";
let storageCount = 0;

const event: LifeEvent = { id: "e1", startedAt: "2026-10-13T00:00:00.000Z", latitude: 35, longitude: 139, photoCount: 0, source: "location", updatedAt: "2026-10-13T00:00:00.000Z" };
const place: Place = { id: "p1", name: "自宅", latitude: 35, longitude: 139, updatedAt: 1, deleted: false };
const correction: Correction = { id: "c1", kind: "exclude", startedAt: 1, endedAt: 2, createdAt: 3, source: "app", deleted: false };

/** A browser with one unsent record, place and correction. */
async function unsent(): Promise<{ storageId: string; epoch: number }> {
  const storageId = `api-test-${storageCount += 1}`;
  let epoch = 0;
  await updateSyncState(storageId, (state) => { state.owner = USER; epoch = state.epoch; });
  await putLocalEvents(storageId, [event]);
  await putLocalPlace(storageId, place);
  await putLocalCorrections(storageId, [correction]);
  return { storageId, epoch };
}

const full = () => Response.json({ error: { code: "storage_limit" } }, { status: 507 });

/** A server with nothing to download; [override] answers some requests differently. */
function server(override: (method: string, path: string) => Response | undefined) {
  const calls: string[] = [];
  vi.stubGlobal("fetch", vi.fn(async (url: string, init: RequestInit = {}) => {
    const method = init.method ?? "GET";
    const path = new URL(url, "http://localhost").pathname.replace("/api/v1", "");
    calls.push(`${method} ${path}`);
    return override(method, path) ?? Response.json(path === "/corrections" ? { data: { corrections: [] } } : { data: [] });
  }));
  return calls;
}

async function waiting({ storageId, epoch }: { storageId: string; epoch: number }) {
  return {
    events: await countDirtyEvents(storageId, epoch),
    places: (await loadDirtyPlaces(storageId, epoch)).length,
    corrections: (await loadDirtyCorrections(storageId, epoch)).length,
  };
}

afterEach(() => vi.unstubAllGlobals());

describe("a storage limit during sync", () => {
  const cases = [
    ["POST /events/batch", { events: 1, places: 0, corrections: 0 }],
    ["PUT /places", { events: 0, places: 1, corrections: 0 }],
    ["PUT /corrections", { events: 0, places: 0, corrections: 1 }],
  ] as const;

  it.each(cases)("from %s leaves only that kind queued and is not a failure", async (limited, left) => {
    const local = await unsent();
    const calls = server((method, path) => `${method} ${path}` === limited ? full() : undefined);
    const outcome = await synchronizeEvents(local.storageId, USER);
    expect(outcome).toMatchObject({ online: true, storageFull: true, rejected: 0, pulled: true });
    expect(outcome.failure).toBeUndefined();
    expect(await waiting(local)).toEqual(left);
    // Everything else still ran, including the reads of the limited kind.
    expect(calls).toEqual(expect.arrayContaining(["POST /events/batch", "GET /events", "PUT /places", "GET /places", "PUT /corrections", "GET /corrections"]));

    server(() => undefined);
    expect(await synchronizeEvents(local.storageId, USER)).toMatchObject({ online: true, storageFull: false });
  });

  it("does not hide another failure", async () => {
    const local = await unsent();
    server((method, path) => method === "PUT" && path === "/places" ? full()
      : method === "PUT" && path === "/corrections" ? new Response("{}", { status: 500 }) : undefined);
    expect(await synchronizeEvents(local.storageId, USER)).toMatchObject({ online: false, failure: "server", storageFull: true });
  });

  it("treats a 507 without the code as a server fault", async () => {
    const local = await unsent();
    server((method, path) => method === "PUT" && path === "/places" ? new Response("{}", { status: 507 }) : undefined);
    expect(await synchronizeEvents(local.storageId, USER)).toMatchObject({ online: false, failure: "server", storageFull: false });
  });
});

describe("the device clock time of a record during sync", () => {
  const deviceStartedAt = "2026-10-12T21:00:00.000Z";

  /** The records a sync uploads. */
  async function uploaded(record: LifeEvent) {
    const storageId = `api-test-${storageCount += 1}`;
    await updateSyncState(storageId, (state) => { state.owner = USER; });
    await putLocalEvents(storageId, [record]);
    const bodies: Array<{ events?: Array<Record<string, unknown>> }> = [];
    server(() => undefined);
    const answer = vi.mocked(fetch).getMockImplementation()!;
    vi.mocked(fetch).mockImplementation(async (url, init) => {
      if (init?.method === "POST") bodies.push(JSON.parse(String(init.body)));
      return answer(url, init);
    });
    await synchronizeEvents(storageId, USER);
    return bodies.flatMap((body) => body.events ?? []);
  }

  it("is uploaded in milliseconds, and left out when there is none", async () => {
    expect(await uploaded({ ...event, deviceStartedAt })).toEqual([expect.objectContaining({ deviceStartedAt: Date.parse(deviceStartedAt) })]);
    const [plain] = await uploaded(event);
    expect(plain).not.toHaveProperty("deviceStartedAt");
  });

  it("is kept from a download", async () => {
    const storageId = `api-test-${storageCount += 1}`;
    await updateSyncState(storageId, (state) => { state.owner = USER; });
    const remote = (id: string, extra: Record<string, unknown>) => ({
      id, startedAt: Date.parse(event.startedAt), latitude: 35, longitude: 139, originalLatitude: null, originalLongitude: null,
      locationSource: null, photoLocationAutoPlacementDisabled: false, accuracyMeters: null, mediaType: null, photoCount: 0,
      source: "location", updatedAt: Date.parse(event.updatedAt), ...extra,
    });
    server((method, path) => method === "GET" && path === "/events"
      ? Response.json({ data: [remote("moved", { deviceStartedAt: Date.parse(deviceStartedAt) }), remote("plain", {})] })
      : undefined);
    await synchronizeEvents(storageId, USER);
    expect(await loadEvent(storageId, "moved")).toMatchObject({ startedAt: event.startedAt, deviceStartedAt });
    expect(await loadEvent(storageId, "plain")).not.toHaveProperty("deviceStartedAt");
  });
});

describe("records removed while a sync runs", () => {
  const remote = {
    id: "remote", startedAt: Date.parse(event.startedAt), latitude: 35, longitude: 139, originalLatitude: null, originalLongitude: null,
    locationSource: null, photoLocationAutoPlacementDisabled: false, accuracyMeters: null, mediaType: null, photoCount: 0,
    source: "location", updatedAt: Date.parse(event.updatedAt),
  };
  const answers: Record<string, unknown> = {
    "/events": { data: [remote], meta: { cursor: "9|remote" } },
    "/places": { data: [place] },
    "/corrections": { data: { corrections: [correction], cursor: 7 } },
  };

  /** Runs a sync and calls [work] while the server is answering GET [path]. */
  async function during(path: string, work: (storageId: string) => Promise<unknown>) {
    const storageId = `api-test-${storageCount += 1}`;
    await updateSyncState(storageId, (state) => { state.owner = USER; });
    server((method, requested) => method === "GET" && answers[requested] ? Response.json(answers[requested]) : undefined);
    const answer = vi.mocked(fetch).getMockImplementation()!;
    vi.mocked(fetch).mockImplementation(async (url, init) => {
      const response = await answer(url, init);
      if ((init?.method ?? "GET") === "GET" && new URL(String(url), "http://localhost").pathname === `/api/v1${path}`) await work(storageId);
      return response;
    });
    return { storageId, outcome: await synchronizeEvents(storageId, USER) };
  }

  it.each(["/events", "/places", "/corrections"])("writes nothing back after the answer of %s", async (path) => {
    const { storageId, outcome } = await during(path, clearEvents);
    expect(outcome).toMatchObject({ stopped: true });
    expect(outcome.failure).toBeUndefined();
    expect(await countEvents(storageId)).toBe(0);
    expect(await loadStoredPlaces(storageId)).toEqual([]);
    expect(await loadCorrections(storageId)).toEqual([]);
    expect(await loadSyncState(storageId)).toMatchObject({ owner: USER, cursors: {}, fullSync: {}, correctionCursors: {} });

    // The next sync starts over and brings the backup in.
    server((method, requested) => method === "GET" && answers[requested] ? Response.json(answers[requested]) : undefined);
    expect(await synchronizeEvents(storageId, USER)).toMatchObject({ online: true, stopped: false });
    expect(await countEvents(storageId)).toBe(1);
  });

  it("does not hand one account's download to the next account", async () => {
    const { storageId } = await during("/events", (id) => replaceRecords(id, "next"));
    expect(await countEvents(storageId)).toBe(0);
    expect(await loadSyncState(storageId)).toMatchObject({ owner: "next", cursors: {} });
  });

  it("sends nothing more once the caller stops it", async () => {
    const local = await unsent();
    const controller = new AbortController();
    const calls = server((method, path) => { if (method === "POST" && path === "/events/batch") controller.abort(); return undefined; });
    expect(await synchronizeEvents(local.storageId, USER, { signal: controller.signal })).toMatchObject({ stopped: true });
    expect(calls).toEqual(["POST /events/batch"]);
  });

  it.each(["/places", "/corrections"])("reads %s again when it failed after the records arrived", async (path) => {
    const storageId = `api-test-${storageCount += 1}`;
    await updateSyncState(storageId, (state) => { state.owner = USER; });
    const reply = (broken: boolean) => server((method, requested) => {
      if (method !== "GET") return undefined;
      if (requested === "/events/head") return Response.json({ data: { cursor: "9|remote" } });
      if (broken && requested === path) return new Response("{}", { status: 500 });
      return answers[requested] ? Response.json(answers[requested]) : undefined;
    });
    reply(true);
    expect(await synchronizeEvents(storageId, USER)).toMatchObject({ online: false, failure: "server" });
    reply(false);
    expect(await synchronizeEvents(storageId, USER)).toMatchObject({ online: true, pulled: true });
    expect([(await loadStoredPlaces(storageId)).length, (await loadCorrections(storageId)).length]).toEqual([1, 1]);
    // Everything was read: an unchanged head now ends the download.
    expect(await synchronizeEvents(storageId, USER)).toMatchObject({ online: true, pulled: false });
  });
});
