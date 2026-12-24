import { dateKey } from "./day";
import type { Correction, EventSource, LifeEvent, Place, SyncCursor } from "./life-log";

// The browser's timeline lives in IndexedDB, one row per record. The app keeps
// only the day on screen in memory and reads everything else through the
// indexes here: by time for a day or an export, and by sync state for the
// records that still have to be uploaded.
const DATABASE_NAME = "remo-timeline";
const DATABASE_VERSION = 3;
const EVENTS = "events";
const PENDING_DELETES = "pendingDeletes";
const DIRTY_DAYS = "dirtyDays";
const PLACES = "places";
const CORRECTIONS = "corrections";
const PHOTO_UPLOADS = "photoUploads";
const STATE = "state";
/** Version 1 only: one queued upload or deletion per record and account. */
const LEGACY_SYNC_QUEUE = "syncQueue";

const BY_TIME = "byTime";
const BY_SYNC = "bySync";

/**
 * `t` is the record's start in milliseconds. `s` is the sync epoch the record
 * was last backed up in: 0 after a local change, and anything below the
 * current epoch means the record still has to be uploaded. `rj` is the
 * server's message when it refused the record: it is not uploaded again (and
 * not counted as pending) until the record changes locally.
 */
type StoredEvent = { storageId: string; id: string; event: LifeEvent; t: number; s: number; rj?: string };
type StoredDeletion = { storageId: string; id: string; deletedAt: number; startedAt?: number; source?: EventSource };
type StoredDirtyDay = { storageId: string; day: string; token: number };
/** `rj` on a place or correction is the epoch the server refused this version in. */
type StoredPlace = { storageId: string; id: string; place: Place; s: number; rj?: number };
type StoredCorrection = { storageId: string; id: string; correction: Correction; s: number; rj?: number };
type StoredUpload = { userId: string; eventId: string };

export type PendingDeletion = Omit<StoredDeletion, "storageId">;
export type DirtyDay = { day: string; token: number };

/**
 * What this browser knows about backing its records up. The records belong to
 * one account at a time (`owner`); raising `epoch` marks every record as not
 * backed up, which is how the records are handed to another account.
 */
export type SyncState = {
  owner?: string;
  epoch: number;
  /** Download cursor per account. */
  cursors: Record<string, SyncCursor>;
  /** Where an interrupted full download continues, per account. */
  fullSync: Record<string, string>;
  /** Correction download cursor per account. */
  correctionCursors: Record<string, number>;
  /** Records the server refused, with the message it gave, by record id. */
  rejected: Record<string, string>;
};

/**
 * The records a sync was working on were removed or handed to another account
 * after it started: what it still holds must not be written.
 */
export class SyncStoppedError extends Error {
  constructor() {
    super("sync stopped");
  }
}

const emptySyncState = (): SyncState => ({ epoch: 1, cursors: {}, fullSync: {}, correctionCursors: {}, rejected: {} });
const syncStateKey = (storageId: string) => `sync:${storageId}`;

/** The stored sync state with every nested record copied, so a change cannot reach the stored copy. */
function copySyncState(stored: Partial<SyncState> | undefined): SyncState {
  return {
    ...emptySyncState(),
    ...stored,
    cursors: { ...stored?.cursors },
    fullSync: { ...stored?.fullSync },
    correctionCursors: { ...stored?.correctionCursors },
    rejected: { ...stored?.rejected },
  };
}

/** Refuses a write of a sync that started in [epoch] when the records have moved on since. */
export function requireEpoch(state: Partial<SyncState> | undefined, epoch: number) {
  if ((state?.epoch ?? emptySyncState().epoch) > epoch) throw new SyncStoppedError();
}

let databasePromise: Promise<IDBDatabase> | undefined;

function readLocalStorage(key: string): string | null {
  try {
    return localStorage.getItem(key);
  } catch {
    return null;
  }
}

function localStorageKeys(): string[] {
  try {
    return Array.from({ length: localStorage.length }, (_, index) => localStorage.key(index)).filter((key): key is string => key !== null);
  } catch {
    return [];
  }
}

/**
 * Version 1 kept a queue of operations per account and the download cursor in
 * localStorage. The account that was backing this browser up becomes the owner
 * of its records, and a record is marked for upload when that account had it
 * queued. Without such an account nothing was ever uploaded, so every record
 * is.
 */
function migrateFromVersion1(database: IDBDatabase, transaction: IDBTransaction) {
  const cursorPrefix = "remo:timeline-sync-cursor:";
  const accounts = localStorageKeys().filter((key) => key.startsWith(cursorPrefix)).map((key) => key.slice(cursorPrefix.length));
  const lastBackup = (userId: string) => Date.parse(readLocalStorage(`remo:backup:last-success:${userId}`) ?? "") || 0;
  const owner = accounts.sort((first, second) => lastBackup(second) - lastBackup(first))[0];
  const state = emptySyncState();
  if (owner) {
    state.owner = owner;
    try {
      const cursor = JSON.parse(readLocalStorage(cursorPrefix + owner) ?? "null") as Partial<SyncCursor> | null;
      if (cursor && typeof cursor.updatedAt === "number" && typeof cursor.id === "string" && cursor.id) {
        state.cursors[owner] = { updatedAt: cursor.updatedAt, id: cursor.id };
      }
    } catch {
      // Without a cursor the next sync downloads everything again.
    }
  }

  const queue = transaction.objectStore(LEGACY_SYNC_QUEUE).getAll() as IDBRequest<Array<{ userId: string; eventId: string; operation: { kind: string } }>>;
  queue.onsuccess = () => {
    const queued = queue.result.filter((row) => row.userId === owner);
    const dirty = new Set(queued.filter((row) => row.operation.kind === "upsert").map((row) => row.eventId));
    const deleted = queued.filter((row) => row.operation.kind === "delete").map((row) => row.eventId);
    const events = transaction.objectStore(EVENTS);
    const storageIds = new Set<string>();
    const walk = events.openCursor();
    walk.onsuccess = () => {
      const cursor = walk.result;
      if (!cursor) {
        const stateStore = transaction.objectStore(STATE);
        const pendingDeletes = transaction.objectStore(PENDING_DELETES);
        storageIds.forEach((storageId) => {
          stateStore.put(state, syncStateKey(storageId));
          deleted.forEach((id) => pendingDeletes.put({ storageId, id, deletedAt: Date.now() } satisfies StoredDeletion));
        });
        database.deleteObjectStore(LEGACY_SYNC_QUEUE);
        return;
      }
      const row = cursor.value as StoredEvent;
      storageIds.add(row.storageId);
      cursor.update({
        ...row,
        t: Date.parse(row.event.startedAt) || 0,
        s: !owner || dirty.has(row.id) ? 0 : state.epoch,
      } satisfies StoredEvent);
      cursor.continue();
    };
  };
}

function openDatabase(): Promise<IDBDatabase> {
  databasePromise ??= new Promise<IDBDatabase>((resolve, reject) => {
    if (typeof indexedDB === "undefined") {
      reject(new Error("IndexedDB is unavailable"));
      return;
    }
    const request = indexedDB.open(DATABASE_NAME, DATABASE_VERSION);
    request.onupgradeneeded = (upgrade) => {
      const database = request.result;
      const transaction = request.transaction!;
      const events = upgrade.oldVersion < 1
        ? database.createObjectStore(EVENTS, { keyPath: ["storageId", "id"] })
        : transaction.objectStore(EVENTS);
      if (upgrade.oldVersion < 1) {
        events.createIndex("storageId", "storageId");
        database.createObjectStore(PHOTO_UPLOADS, { keyPath: ["userId", "eventId"] }).createIndex("userId", "userId");
        database.createObjectStore(STATE);
      }
      if (upgrade.oldVersion < 2) {
        events.createIndex(BY_TIME, ["storageId", "t"]);
        events.createIndex(BY_SYNC, ["storageId", "s"]);
        database.createObjectStore(PENDING_DELETES, { keyPath: ["storageId", "id"] });
        database.createObjectStore(DIRTY_DAYS, { keyPath: ["storageId", "day"] });
        database.createObjectStore(PLACES, { keyPath: ["storageId", "id"] });
      }
      if (upgrade.oldVersion < 3) database.createObjectStore(CORRECTIONS, { keyPath: ["storageId", "id"] });
      if (upgrade.oldVersion === 1) migrateFromVersion1(database, transaction);
    };
    request.onsuccess = () => {
      const database = request.result;
      // Another tab upgrading the schema closes this connection; reopen lazily.
      database.onversionchange = () => { database.close(); databasePromise = undefined; };
      // Safari can drop the connection ("Connection to Indexed Database server
      // lost") without a version change. Forget it so the next call reopens.
      database.onclose = () => { databasePromise = undefined; };
      resolve(database);
    };
    request.onerror = () => reject(request.error ?? new Error("Could not open timeline storage"));
    request.onblocked = () => reject(new Error("Timeline storage is blocked by another tab"));
  }).catch((error: unknown) => {
    databasePromise = undefined;
    throw error;
  });
  return databasePromise;
}

function requestResult<T>(request: IDBRequest<T>): Promise<T> {
  return new Promise((resolve, reject) => {
    request.onsuccess = () => resolve(request.result);
    request.onerror = () => reject(request.error ?? new Error("Timeline storage request failed"));
  });
}

async function transact<T>(stores: string[], mode: IDBTransactionMode, work: (transaction: IDBTransaction) => T | Promise<T>): Promise<T> {
  const database = await openDatabase();
  const transaction = database.transaction(stores, mode);
  const done = new Promise<void>((resolve, reject) => {
    transaction.oncomplete = () => resolve();
    transaction.onerror = () => reject(transaction.error ?? new Error("Timeline storage transaction failed"));
    transaction.onabort = () => reject(transaction.error ?? new Error("Timeline storage transaction aborted"));
  });
  let result: T;
  try {
    result = await work(transaction);
  } catch (error) {
    // The failed work aborts the transaction; its own promise must not be
    // left unhandled while the failure is reported through this one.
    done.catch(() => undefined);
    throw error;
  }
  await done;
  return result;
}

const everyKeyOf = (owner: string) => IDBKeyRange.bound([owner], [owner, []]);
const timeOf = (event: LifeEvent) => Date.parse(event.startedAt) || 0;
const updatedAtOf = (event: LifeEvent) => Date.parse(event.updatedAt) || 0;

/** A day whose records changed has to have its stays detected again. */
function markDay(transaction: IDBTransaction, storageId: string, time: number, touched: Set<string>) {
  const day = dateKey(time);
  if (touched.has(day)) return;
  touched.add(day);
  transaction.objectStore(DIRTY_DAYS).put({ storageId, day, token: Date.now() + Math.random() } satisfies StoredDirtyDay);
}

/** Every local day a correction covers has to have its stays detected again. */
function markCorrectionDays(transaction: IDBTransaction, storageId: string, correction: Correction, touched: Set<string>) {
  const last = dateKey(correction.endedAt);
  for (let time = correction.startedAt, day = dateKey(time); ; ) {
    markDay(transaction, storageId, time, touched);
    if (day >= last) break;
    const next = new Date(`${day}T00:00:00`);
    next.setDate(next.getDate() + 1);
    time = next.getTime();
    day = dateKey(time);
  }
}

// ---- Records -----------------------------------------------------------------

/** Records that start in [from, to), oldest first. */
export async function loadEventsInRange(storageId: string, from: number, to: number): Promise<LifeEvent[]> {
  return transact([EVENTS], "readonly", async (transaction) => {
    const range = IDBKeyRange.bound([storageId, from], [storageId, to], false, true);
    const rows = await requestResult(transaction.objectStore(EVENTS).index(BY_TIME).getAll(range) as IDBRequest<StoredEvent[]>);
    return rows.map((row) => row.event);
  });
}

export async function loadEvent(storageId: string, id: string): Promise<LifeEvent | undefined> {
  return transact([EVENTS], "readonly", async (transaction) => {
    const row = await requestResult(transaction.objectStore(EVENTS).get([storageId, id]) as IDBRequest<StoredEvent | undefined>);
    return row?.event;
  });
}

export async function countEvents(storageId: string): Promise<number> {
  return transact([EVENTS], "readonly", (transaction) =>
    requestResult(transaction.objectStore(EVENTS).index(BY_TIME).count(IDBKeyRange.bound([storageId, -Infinity], [storageId, Infinity]))));
}

/**
 * Every local day that has a record, oldest first. Reads one key per day.
 * [range] limits it to the records from `from` up to, not including, `to`.
 */
export async function listRecordedDays(storageId: string, range?: { from: number; to: number }): Promise<string[]> {
  return transact([EVENTS], "readonly", (transaction) => new Promise<string[]>((resolve, reject) => {
    const days: string[] = [];
    const walk = transaction.objectStore(EVENTS).index(BY_TIME)
      .openKeyCursor(IDBKeyRange.bound([storageId, range?.from ?? -Infinity], [storageId, range?.to ?? Infinity], false, range !== undefined));
    walk.onerror = () => reject(walk.error ?? new Error("Could not list recorded days"));
    walk.onsuccess = () => {
      const cursor = walk.result;
      if (!cursor) {
        resolve(days);
        return;
      }
      const time = (cursor.key as [string, number])[1];
      const day = dateKey(time);
      days.push(day);
      const next = new Date(`${day}T00:00:00`);
      next.setDate(next.getDate() + 1);
      // Continuing past the end of the range is not an error: the cursor just ends.
      cursor.continue([storageId, next.getTime()]);
    };
  }));
}

/** Writes records created or edited on this device; they are uploaded on the next backup. */
export async function putLocalEvents(storageId: string, events: LifeEvent[]): Promise<void> {
  if (!events.length) return;
  await transact([EVENTS, DIRTY_DAYS, PENDING_DELETES, STATE], "readwrite", async (transaction) => {
    const store = transaction.objectStore(EVENTS);
    const pendingDeletes = transaction.objectStore(PENDING_DELETES);
    const stateStore = transaction.objectStore(STATE);
    const stored = await requestResult(stateStore.get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>);
    const rejected = { ...stored?.rejected };
    let retried = false;
    const touched = new Set<string>();
    await Promise.all(events.map(async (event) => {
      const previous = await requestResult(store.get([storageId, event.id]) as IDBRequest<StoredEvent | undefined>);
      if (previous && previous.t !== timeOf(event)) markDay(transaction, storageId, previous.t, touched);
      markDay(transaction, storageId, timeOf(event), touched);
      store.put({ storageId, id: event.id, event, t: timeOf(event), s: 0 } satisfies StoredEvent);
      // Writing a record again takes back a deletion that was not sent yet,
      // and an edit retries a record the server refused.
      pendingDeletes.delete([storageId, event.id]);
      if (event.id in rejected) {
        delete rejected[event.id];
        retried = true;
      }
    }));
    if (retried) stateStore.put({ ...copySyncState(stored), rejected }, syncStateKey(storageId));
  });
}

/**
 * Deletes records on this device. When the records are backed up to an
 * account, the deletions are queued so the backup and the other devices drop
 * them too. Returns the records that existed.
 */
export async function deleteLocalEvents(storageId: string, ids: string[]): Promise<LifeEvent[]> {
  if (!ids.length) return [];
  return transact([EVENTS, DIRTY_DAYS, PENDING_DELETES, STATE], "readwrite", async (transaction) => {
    const store = transaction.objectStore(EVENTS);
    const state = await requestResult(transaction.objectStore(STATE).get(syncStateKey(storageId)) as IDBRequest<SyncState | undefined>);
    const touched = new Set<string>();
    const removed: LifeEvent[] = [];
    const deletedAt = Date.now();
    await Promise.all(ids.map(async (id) => {
      const row = await requestResult(store.get([storageId, id]) as IDBRequest<StoredEvent | undefined>);
      if (!row) return;
      removed.push(row.event);
      store.delete([storageId, id]);
      markDay(transaction, storageId, row.t, touched);
      if (state?.owner) {
        transaction.objectStore(PENDING_DELETES).put({ storageId, id, deletedAt, startedAt: row.t, source: row.event.source } satisfies StoredDeletion);
      }
    }));
    // A deleted record is no longer one that cannot be backed up.
    const rejected = { ...state?.rejected };
    if (removed.some((event) => event.id in rejected)) {
      removed.forEach((event) => { delete rejected[event.id]; });
      transaction.objectStore(STATE).put({ ...copySyncState(state), rejected }, syncStateKey(storageId));
    }
    return removed;
  });
}

/**
 * Applies what a download returned. A record from the backup is taken when it
 * is missing here or newer than the local copy; a record deleted on another
 * device is removed unless it was edited here after that deletion. Returns the
 * ids removed and whether anything changed. Throws [SyncStoppedError] when the
 * records were removed after the sync of [epoch] started.
 */
export async function applyRemoteChanges(
  storageId: string,
  events: LifeEvent[],
  deletions: Array<{ id: string; deletedAt: number }>,
  epoch: number,
): Promise<{ changed: boolean; removedIds: string[] }> {
  if (!events.length && !deletions.length) return { changed: false, removedIds: [] };
  return transact([EVENTS, DIRTY_DAYS, PENDING_DELETES, STATE], "readwrite", async (transaction) => {
    const store = transaction.objectStore(EVENTS);
    const pendingDeletes = transaction.objectStore(PENDING_DELETES);
    const stateStore = transaction.objectStore(STATE);
    const stored = await requestResult(stateStore.get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>);
    requireEpoch(stored, epoch);
    const rejected = { ...stored?.rejected };
    let retried = false;
    const touched = new Set<string>();
    const removedIds: string[] = [];
    let changed = false;
    await Promise.all(events.map(async (event) => {
      const [local, pendingDelete] = await Promise.all([
        requestResult(store.get([storageId, event.id]) as IDBRequest<StoredEvent | undefined>),
        requestResult(pendingDeletes.getKey([storageId, event.id])),
      ]);
      // A record deleted here stays deleted until that deletion has been sent.
      if (pendingDelete !== undefined) return;
      if (local && updatedAtOf(local.event) >= updatedAtOf(event)) return;
      if (local && local.t !== timeOf(event)) markDay(transaction, storageId, local.t, touched);
      markDay(transaction, storageId, timeOf(event), touched);
      store.put({ storageId, id: event.id, event, t: timeOf(event), s: epoch } satisfies StoredEvent);
      // The copy from the backup is backed up: it is no longer refused.
      if (event.id in rejected) {
        delete rejected[event.id];
        retried = true;
      }
      changed = true;
    }));
    await Promise.all(deletions.map(async ({ id, deletedAt }) => {
      const local = await requestResult(store.get([storageId, id]) as IDBRequest<StoredEvent | undefined>);
      if (!local || updatedAtOf(local.event) > deletedAt) return;
      store.delete([storageId, id]);
      markDay(transaction, storageId, local.t, touched);
      if (id in rejected) {
        delete rejected[id];
        retried = true;
      }
      removedIds.push(id);
      changed = true;
    }));
    if (retried) stateStore.put({ ...copySyncState(stored), rejected }, syncStateKey(storageId));
    return { changed, removedIds };
  });
}

/** Records that have not been backed up in the current epoch. */
export async function loadDirtyEvents(storageId: string, epoch: number, limit: number): Promise<LifeEvent[]> {
  return transact([EVENTS], "readonly", async (transaction) => {
    const range = IDBKeyRange.bound([storageId, -Infinity], [storageId, epoch], false, true);
    const rows = await requestResult(transaction.objectStore(EVENTS).index(BY_SYNC).getAll(range, limit) as IDBRequest<StoredEvent[]>);
    return rows.map((row) => row.event);
  });
}

export async function countDirtyEvents(storageId: string, epoch: number): Promise<number> {
  return transact([EVENTS], "readonly", (transaction) =>
    requestResult(transaction.objectStore(EVENTS).index(BY_SYNC).count(IDBKeyRange.bound([storageId, -Infinity], [storageId, epoch], false, true))));
}

/** Marks sent records as backed up, unless they were edited while the request was in flight. */
export async function markEventsSynced(storageId: string, sent: LifeEvent[], epoch: number): Promise<void> {
  if (!sent.length) return;
  await transact([EVENTS], "readwrite", async (transaction) => {
    const store = transaction.objectStore(EVENTS);
    await Promise.all(sent.map(async (event) => {
      const row = await requestResult(store.get([storageId, event.id]) as IDBRequest<StoredEvent | undefined>);
      // A record that was refused before is backed up now: the flag goes.
      if (row && row.event.updatedAt === event.updatedAt) {
        store.put({ storageId, id: row.id, event: row.event, t: row.t, s: epoch } satisfies StoredEvent);
      }
    }));
  });
}

/**
 * Remembers the records the server refused in [epoch]. They stay on this
 * device but are not uploaded again, and no longer count as pending, until
 * they change locally; the message is kept so the app can say why.
 */
export async function markEventsRejected(storageId: string, sent: LifeEvent[], messages: Map<string, string>, epoch: number): Promise<void> {
  if (!sent.length) return;
  await transact([EVENTS, STATE], "readwrite", async (transaction) => {
    const store = transaction.objectStore(EVENTS);
    const stateStore = transaction.objectStore(STATE);
    const stored = await requestResult(stateStore.get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>);
    const rejected = { ...stored?.rejected };
    let flagged = false;
    await Promise.all(sent.map(async (event) => {
      const message = messages.get(event.id);
      if (message === undefined) return;
      const row = await requestResult(store.get([storageId, event.id]) as IDBRequest<StoredEvent | undefined>);
      // Edited while the request was in flight: that version has to go out.
      if (!row || row.event.updatedAt !== event.updatedAt) return;
      store.put({ ...row, s: epoch, rj: message } satisfies StoredEvent);
      rejected[event.id] = message;
      flagged = true;
    }));
    if (flagged) stateStore.put({ ...copySyncState(stored), rejected }, syncStateKey(storageId));
  });
}

/** Forgets that the server refused [ids]: they were just backed up. */
export async function forgetRejectedEvents(storageId: string, ids: string[]): Promise<void> {
  if (!ids.length) return;
  await transact([STATE], "readwrite", async (transaction) => {
    const store = transaction.objectStore(STATE);
    const stored = await requestResult(store.get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>);
    if (!stored?.rejected) return;
    const rejected = { ...stored.rejected };
    let removed = false;
    ids.forEach((id) => {
      if (id in rejected) {
        delete rejected[id];
        removed = true;
      }
    });
    if (removed) store.put({ ...copySyncState(stored), rejected }, syncStateKey(storageId));
  });
}

/** Records the server refused, with the message it gave: they cannot be backed up. */
export async function loadRejectedEvents(storageId: string): Promise<Map<string, string>> {
  return new Map(Object.entries((await loadSyncState(storageId)).rejected));
}

/** Ids of the records the server refused: their previews are not uploaded either. */
export async function loadRejectedEventIds(storageId: string): Promise<Set<string>> {
  return new Set(Object.keys((await loadSyncState(storageId)).rejected));
}

export async function loadPendingDeletes(storageId: string, limit?: number): Promise<PendingDeletion[]> {
  return transact([PENDING_DELETES], "readonly", async (transaction) => {
    const rows = await requestResult(transaction.objectStore(PENDING_DELETES).getAll(everyKeyOf(storageId), limit) as IDBRequest<StoredDeletion[]>);
    return rows.map(({ id, deletedAt, startedAt, source }) => ({ id, deletedAt, startedAt, source }));
  });
}

export async function removePendingDeletes(storageId: string, sent: PendingDeletion[]): Promise<void> {
  if (!sent.length) return;
  await transact([PENDING_DELETES], "readwrite", async (transaction) => {
    const store = transaction.objectStore(PENDING_DELETES);
    await Promise.all(sent.map(async (deletion) => {
      const current = await requestResult(store.get([storageId, deletion.id]) as IDBRequest<StoredDeletion | undefined>);
      if (current?.deletedAt === deletion.deletedAt) store.delete([storageId, deletion.id]);
    }));
  });
}

/**
 * Removes this device's records, everything queued for them and every download
 * position, and hands the empty storage to [owner] when one is given. The new
 * epoch stops a sync that is still running, here or in another tab, from
 * writing the removed records back.
 */
export async function clearStoredEvents(storageId: string, owner?: string): Promise<void> {
  await transact([EVENTS, DIRTY_DAYS, PENDING_DELETES, PLACES, CORRECTIONS, STATE], "readwrite", async (transaction) => {
    [EVENTS, DIRTY_DAYS, PENDING_DELETES, PLACES, CORRECTIONS].forEach((name) => transaction.objectStore(name).delete(everyKeyOf(storageId)));
    const store = transaction.objectStore(STATE);
    const stored = copySyncState(await requestResult(store.get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>));
    store.put({ ...emptySyncState(), owner: owner ?? stored.owner, epoch: stored.epoch + 1 }, syncStateKey(storageId));
  });
}

// ---- Days whose stays are stale -------------------------------------------------

export async function loadDirtyDays(storageId: string): Promise<DirtyDay[]> {
  return transact([DIRTY_DAYS], "readonly", async (transaction) => {
    const rows = await requestResult(transaction.objectStore(DIRTY_DAYS).getAll(everyKeyOf(storageId)) as IDBRequest<StoredDirtyDay[]>);
    return rows.map(({ day, token }) => ({ day, token }));
  });
}

/** Forgets days that were recomputed, unless their records changed again meanwhile. */
export async function clearDirtyDays(storageId: string, days: DirtyDay[]): Promise<void> {
  if (!days.length) return;
  await transact([DIRTY_DAYS], "readwrite", async (transaction) => {
    const store = transaction.objectStore(DIRTY_DAYS);
    await Promise.all(days.map(async ({ day, token }) => {
      const current = await requestResult(store.get([storageId, day]) as IDBRequest<StoredDirtyDay | undefined>);
      if (current?.token === token) store.delete([storageId, day]);
    }));
  });
}

// ---- Sync state ---------------------------------------------------------------

export async function loadSyncState(storageId: string): Promise<SyncState> {
  return transact([STATE], "readonly", async (transaction) => {
    const stored = await requestResult(transaction.objectStore(STATE).get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>);
    return copySyncState(stored);
  });
}

/** Reads, changes and writes the sync state in one transaction. */
export async function updateSyncState(storageId: string, change: (state: SyncState) => void): Promise<SyncState> {
  return transact([STATE], "readwrite", async (transaction) => {
    const store = transaction.objectStore(STATE);
    const stored = await requestResult(store.get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>);
    const state = copySyncState(stored);
    change(state);
    store.put(state, syncStateKey(storageId));
    return state;
  });
}

// ---- Places -------------------------------------------------------------------

export async function loadStoredPlaces(storageId: string): Promise<Place[]> {
  return transact([PLACES], "readonly", async (transaction) => {
    const rows = await requestResult(transaction.objectStore(PLACES).getAll(everyKeyOf(storageId)) as IDBRequest<StoredPlace[]>);
    return rows.map((row) => row.place);
  });
}

export async function putLocalPlace(storageId: string, place: Place): Promise<void> {
  await transact([PLACES], "readwrite", (transaction) => {
    transaction.objectStore(PLACES).put({ storageId, id: place.id, place, s: 0 } satisfies StoredPlace);
  });
}

export async function loadDirtyPlaces(storageId: string, epoch: number): Promise<Place[]> {
  return transact([PLACES], "readonly", async (transaction) => {
    const rows = await requestResult(transaction.objectStore(PLACES).getAll(everyKeyOf(storageId)) as IDBRequest<StoredPlace[]>);
    return rows.filter((row) => row.s < epoch).map((row) => row.place);
  });
}

export async function markPlacesSynced(storageId: string, sent: Place[], epoch: number, refused: ReadonlySet<string> = new Set()): Promise<void> {
  if (!sent.length) return;
  await transact([PLACES], "readwrite", async (transaction) => {
    const store = transaction.objectStore(PLACES);
    await Promise.all(sent.map(async (place) => {
      const row = await requestResult(store.get([storageId, place.id]) as IDBRequest<StoredPlace | undefined>);
      if (row && row.place.updatedAt === place.updatedAt) store.put({ ...row, s: epoch, rj: refused.has(place.id) ? epoch : undefined } satisfies StoredPlace);
    }));
  });
}

/**
 * Takes the places that are newer than the local copy. [epoch] is the sync's,
 * or 0 for imported places, which still have to be uploaded. Returns whether
 * anything changed.
 */
export async function applyRemotePlaces(storageId: string, places: Place[], epoch: number): Promise<boolean> {
  if (!places.length) return false;
  return transact([PLACES, STATE], "readwrite", async (transaction) => {
    if (epoch > 0) requireEpoch(await requestResult(transaction.objectStore(STATE).get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>), epoch);
    const store = transaction.objectStore(PLACES);
    let changed = false;
    await Promise.all(places.map(async (place) => {
      const row = await requestResult(store.get([storageId, place.id]) as IDBRequest<StoredPlace | undefined>);
      if (row && row.place.updatedAt >= place.updatedAt) return;
      store.put({ storageId, id: place.id, place, s: epoch } satisfies StoredPlace);
      changed = true;
    }));
    return changed;
  });
}

// ---- Corrections ----------------------------------------------------------------

/** Every correction of this device, deleted ones included, oldest first. */
export async function loadCorrections(storageId: string): Promise<Correction[]> {
  return transact([CORRECTIONS], "readonly", async (transaction) => {
    const rows = await requestResult(transaction.objectStore(CORRECTIONS).getAll(everyKeyOf(storageId)) as IDBRequest<StoredCorrection[]>);
    return rows.map((row) => row.correction).sort((first, second) => first.createdAt - second.createdAt || first.id.localeCompare(second.id));
  });
}

/** Writes corrections created or deleted on this device; they are uploaded on the next backup. */
export async function putLocalCorrections(storageId: string, corrections: Correction[]): Promise<void> {
  if (!corrections.length) return;
  await transact([CORRECTIONS, DIRTY_DAYS], "readwrite", (transaction) => {
    const store = transaction.objectStore(CORRECTIONS);
    const touched = new Set<string>();
    for (const correction of corrections) {
      store.put({ storageId, id: correction.id, correction, s: 0 } satisfies StoredCorrection);
      markCorrectionDays(transaction, storageId, correction, touched);
    }
  });
}

export async function loadDirtyCorrections(storageId: string, epoch: number): Promise<Correction[]> {
  return transact([CORRECTIONS], "readonly", async (transaction) => {
    const rows = await requestResult(transaction.objectStore(CORRECTIONS).getAll(everyKeyOf(storageId)) as IDBRequest<StoredCorrection[]>);
    return rows.filter((row) => row.s < epoch).map((row) => row.correction);
  });
}

/** Marks sent corrections as backed up, unless one was deleted while the request was in flight. */
export async function markCorrectionsSynced(storageId: string, sent: Correction[], epoch: number, refused: ReadonlySet<string> = new Set()): Promise<void> {
  if (!sent.length) return;
  await transact([CORRECTIONS], "readwrite", async (transaction) => {
    const store = transaction.objectStore(CORRECTIONS);
    await Promise.all(sent.map(async (correction) => {
      const row = await requestResult(store.get([storageId, correction.id]) as IDBRequest<StoredCorrection | undefined>);
      if (row && row.correction.deleted === correction.deleted) store.put({ ...row, s: epoch, rj: refused.has(correction.id) ? epoch : undefined } satisfies StoredCorrection);
    }));
  });
}

/**
 * Takes the corrections from the backup: new ones are added, and a correction
 * deleted elsewhere is deleted here. A correction never changes otherwise.
 * Returns whether anything changed.
 */
export async function applyRemoteCorrections(storageId: string, corrections: Correction[], epoch: number): Promise<boolean> {
  if (!corrections.length) return false;
  return transact([CORRECTIONS, DIRTY_DAYS, STATE], "readwrite", async (transaction) => {
    requireEpoch(await requestResult(transaction.objectStore(STATE).get(syncStateKey(storageId)) as IDBRequest<Partial<SyncState> | undefined>), epoch);
    const store = transaction.objectStore(CORRECTIONS);
    const touched = new Set<string>();
    let changed = false;
    await Promise.all(corrections.map(async (correction) => {
      const row = await requestResult(store.get([storageId, correction.id]) as IDBRequest<StoredCorrection | undefined>);
      if (row && (row.correction.deleted || !correction.deleted)) return;
      // A local deletion that has not been sent yet is kept as it is.
      const next = row ? { ...row.correction, deleted: true } : correction;
      store.put({ storageId, id: correction.id, correction: next, s: row && row.s < epoch ? row.s : epoch } satisfies StoredCorrection);
      markCorrectionDays(transaction, storageId, next, touched);
      changed = true;
    }));
    return changed;
  });
}

/** How many places and corrections the server refused in [epoch] and that have not changed since. */
export async function countRefusedPlacesAndCorrections(storageId: string, epoch: number): Promise<number> {
  return transact([PLACES, CORRECTIONS], "readonly", async (transaction) => {
    const stores = await Promise.all([PLACES, CORRECTIONS].map((name) =>
      requestResult(transaction.objectStore(name).getAll(everyKeyOf(storageId)) as IDBRequest<Array<StoredPlace | StoredCorrection>>)));
    return stores.flat().filter((row) => row.rj === epoch).length;
  });
}

// ---- Photo backup markers ----------------------------------------------------

export async function loadUploadedPhotoIds(userId: string): Promise<Set<string>> {
  return transact([PHOTO_UPLOADS], "readonly", async (transaction) => {
    const rows = await requestResult(transaction.objectStore(PHOTO_UPLOADS).index("userId").getAll(userId) as IDBRequest<StoredUpload[]>);
    return new Set(rows.map((row) => row.eventId));
  });
}

export async function markPhotoUploaded(userId: string, eventId: string): Promise<void> {
  await transact([PHOTO_UPLOADS], "readwrite", (transaction) => {
    transaction.objectStore(PHOTO_UPLOADS).put({ userId, eventId } satisfies StoredUpload);
  });
}

export async function clearUploadedPhotoIds(userId: string): Promise<void> {
  await transact([PHOTO_UPLOADS], "readwrite", (transaction) => {
    transaction.objectStore(PHOTO_UPLOADS).delete(everyKeyOf(userId));
  });
}

// ---- Migration from localStorage ----------------------------------------------

/**
 * Moves one localStorage value into IndexedDB. The localStorage copy is removed
 * only after the IndexedDB write committed, so an interrupted migration is
 * simply retried on the next start.
 */
export async function migrateLocalStorageValue(key: string, write: (raw: string) => Promise<void>): Promise<void> {
  const raw = readLocalStorage(key);
  if (raw === null) return;
  await write(raw);
  try {
    localStorage.removeItem(key);
  } catch {
    // Left in place; the next migration rewrites the same rows.
  }
}

/** Asks the browser not to evict the timeline, which may exist only here. */
export async function requestPersistentStorage(): Promise<void> {
  try {
    if (navigator.storage?.persisted && !(await navigator.storage.persisted())) await navigator.storage.persist?.();
  } catch {
    // Best effort: without it the browser may evict data under storage pressure.
  }
}

export type StorageUsage = { usageBytes: number; quotaBytes: number; persisted: boolean };

export async function storageUsage(): Promise<StorageUsage | undefined> {
  try {
    if (!navigator.storage?.estimate) return undefined;
    const [estimate, persisted] = await Promise.all([
      navigator.storage.estimate(),
      navigator.storage.persisted?.() ?? Promise.resolve(false),
    ]);
    if (estimate.usage === undefined || estimate.quota === undefined) return undefined;
    return { usageBytes: estimate.usage, quotaBytes: estimate.quota, persisted };
  } catch {
    return undefined;
  }
}

/** Closes the connection so a test can delete or reopen the database. */
export async function closeDatabaseForTests(): Promise<void> {
  const database = await databasePromise?.catch(() => undefined);
  database?.close();
  databasePromise = undefined;
}
