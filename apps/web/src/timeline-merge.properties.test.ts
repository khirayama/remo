/**
 * Property-based checks for the download merge in timeline-db.ts
 * (`applyRemoteChanges`). They generate local records, backup records and
 * deletions and assert the merge rules over all of them, not just the cases
 * someone wrote by hand in life-log.test.ts.
 *
 * Covered by .claude/skills/verify-timeline-merge. Run:
 *   cd apps/web && npx vitest run src/timeline-merge.properties.test.ts
 */
import "fake-indexeddb/auto";
import * as fc from "fast-check";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { claimRecords, type LifeEvent } from "./life-log";
import {
  applyRemoteChanges,
  closeDatabaseForTests,
  deleteLocalEvents,
  loadEvent,
  loadPendingDeletes,
  putLocalEvents,
} from "./timeline-db";

const BASE_MS = Date.UTC(2026, 0, 1);
const RANGE_MS = 90 * 86_400_000;

/** A timestamp inside a fixed 2026 window, so every generated date is valid. */
const timestamp = fc.integer({ min: BASE_MS, max: BASE_MS + RANGE_MS });
const iso = (ms: number) => new Date(ms).toISOString();
const clamp = (ms: number) => Math.min(BASE_MS + RANGE_MS, Math.max(BASE_MS, ms));
/**
 * Two timestamps where equality is common. The tie is the case the guard
 * decides, and uniform random integers almost never produce it.
 */
const timePair = fc.tuple(timestamp, fc.integer({ min: -RANGE_MS, max: RANGE_MS }), fc.boolean())
  .map(([first, delta, tie]) => ({ first, second: tie ? first : clamp(first + delta) }));

/** A valid record; `latitude` distinguishes the local and backup copies. */
function record(id: string, updatedAtMs: number, latitude: number): LifeEvent {
  return {
    id,
    startedAt: iso(BASE_MS),
    latitude,
    longitude: 139.76,
    photoCount: 0,
    source: "location",
    updatedAt: iso(updatedAtMs),
  };
}

/**
 * fast-check prints the seed on failure. Set MERGE_SEED to replay that exact
 * run; the check is otherwise random but deterministic per seed.
 */
function runOptions(numRuns: number): { numRuns: number; seed?: number } {
  // The web app's tsconfig has no Node types, so reach env through a narrow cast.
  const env = (globalThis as { process?: { env?: Record<string, string | undefined> } }).process?.env;
  const seed = Number(env?.MERGE_SEED);
  return Number.isFinite(seed) ? { numRuns, seed } : { numRuns };
}

let caseId = 0;
/** A fresh storage id per generated case, so cases never share rows. */
function storage(): string {
  caseId += 1;
  return `property:${Date.now()}:${caseId}`;
}

async function readAll(storageId: string, ids: string[]): Promise<Array<LifeEvent | undefined>> {
  return Promise.all(ids.map((id) => loadEvent(storageId, id)));
}

const previousLocalStorage = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
beforeEach(() => {
  const values = new Map<string, string>();
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      get length() { return values.size; },
      key: (index: number) => [...values.keys()][index] ?? null,
      getItem: (key: string) => values.get(key) ?? null,
      setItem: (key: string, value: string) => { values.set(key, value); },
      removeItem: (key: string) => { values.delete(key); },
    },
  });
});
afterEach(async () => {
  vi.unstubAllGlobals();
  await closeDatabaseForTests();
  if (previousLocalStorage) Object.defineProperty(globalThis, "localStorage", previousLocalStorage);
  else delete (globalThis as { localStorage?: Storage }).localStorage;
});

describe("applyRemoteChanges merge properties", () => {
  // Property 1: "他端末の編集は、ローカルより新しければ取り込む".
  // The backup copy is adopted exactly when it is strictly newer; an equal
  // timestamp keeps the local copy (otherwise a re-download would revert an
  // edit made in the same millisecond).
  it("adopts a backup record exactly when it is strictly newer", async () => {
    await fc.assert(fc.asyncProperty(timePair, async ({ first: localMs, second: remoteMs }) => {
      const storageId = storage();
      await putLocalEvents(storageId, [record("e1", localMs, 1)]);

      const result = await applyRemoteChanges(storageId, [record("e1", remoteMs, 2)], [], 1);
      const stored = await loadEvent(storageId, "e1");

      if (remoteMs > localMs) {
        expect(stored).toMatchObject({ updatedAt: iso(remoteMs), latitude: 2 });
        expect(result.changed).toBe(true);
      } else {
        expect(stored).toMatchObject({ updatedAt: iso(localMs), latitude: 1 });
        expect(result.changed).toBe(false);
      }
    }), { ...runOptions(60) });
  });

  // Property 2: "削除は、その削除より後に編集していない限り伝わる".
  // A deletion removes the local copy unless the local edit is strictly newer.
  it("keeps a local record only when it was edited after the backup's deletion", async () => {
    await fc.assert(fc.asyncProperty(timePair, async ({ first: localMs, second: deletedAtMs }) => {
      const storageId = storage();
      await putLocalEvents(storageId, [record("e1", localMs, 1)]);

      const result = await applyRemoteChanges(storageId, [], [{ id: "e1", deletedAt: deletedAtMs }], 1);
      const stored = await loadEvent(storageId, "e1");

      if (localMs > deletedAtMs) {
        expect(stored).toMatchObject({ updatedAt: iso(localMs) });
        expect(result).toEqual({ changed: false, removedIds: [] });
      } else {
        expect(stored).toBeUndefined();
        expect(result).toEqual({ changed: true, removedIds: ["e1"] });
      }
    }), { ...runOptions(60) });
  });

  // Property 3: a download applied twice leaves the same state and reports no
  // change the second time. Without this, a retried page makes every record
  // dirty again and re-uploads the whole backup.
  //
  // The server never sends one id as both an event and a deletion: a
  // tombstoned row goes to `deletions` and not to `events`
  // (apps/api/src/lib/life-events.ts, addEventRow). The generator keeps that
  // contract, so an id is either an event or a deletion, never both.
  it("is idempotent: applying the same download twice changes nothing the second time", async () => {
    await fc.assert(fc.asyncProperty(
      fc.array(fc.tuple(timestamp, timestamp), { minLength: 0, maxLength: 2 }),
      fc.array(fc.tuple(timestamp, timestamp), { minLength: 1, maxLength: 2 }),
      async (eventRows, deletionRows) => {
        const storageId = storage();
        const eventIds = eventRows.map((_, index) => `e${index}`);
        const deletionIds = deletionRows.map((_, index) => `d${index}`);
        const ids = [...eventIds, ...deletionIds];
        // A local copy exists for every id, at an independently generated time.
        await putLocalEvents(storageId, [
          ...eventRows.map(([localMs], index) => record(eventIds[index], localMs, 1)),
          ...deletionRows.map(([localMs], index) => record(deletionIds[index], localMs, 1)),
        ]);
        const events = eventRows.map(([, remoteMs], index) => record(eventIds[index], remoteMs, 2));
        const deletions = deletionRows.map(([, deletedMs], index) => ({ id: deletionIds[index], deletedAt: deletedMs }));

        await applyRemoteChanges(storageId, events, deletions, 1);
        const afterFirst = await readAll(storageId, ids);
        const second = await applyRemoteChanges(storageId, events, deletions, 2);
        const afterSecond = await readAll(storageId, ids);

        expect(afterSecond).toEqual(afterFirst);
        expect(second).toEqual({ changed: false, removedIds: [] });
      },
    ), { ...runOptions(40) });
  });

  // Property 4: "A record deleted here stays deleted until that deletion has
  // been sent." A backup copy, however new, must not resurrect it.
  it("does not resurrect a record whose local deletion is still queued", async () => {
    await fc.assert(fc.asyncProperty(timestamp, timestamp, async (localMs, remoteMs) => {
      const storageId = storage();
      await putLocalEvents(storageId, [record("e1", localMs, 1)]);
      await claimRecords(storageId, "user-1");
      await deleteLocalEvents(storageId, ["e1"]);

      const result = await applyRemoteChanges(storageId, [record("e1", remoteMs, 2)], [], 1);

      expect(await loadEvent(storageId, "e1")).toBeUndefined();
      expect(result).toEqual({ changed: false, removedIds: [] });
      expect((await loadPendingDeletes(storageId)).map((deletion) => deletion.id)).toEqual(["e1"]);
    }), { ...runOptions(40) });
  });
});
