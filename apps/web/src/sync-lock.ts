/** Waits for the lock and returns its release. Without Web Locks every tab is on its own, as before. */
function acquire(name: string, options: LockOptions): Promise<() => void> {
  if (!globalThis.navigator?.locks) return Promise.resolve(() => {});
  return new Promise((resolve, reject) => {
    navigator.locks.request(name, options, () => new Promise<void>((release) => resolve(release))).catch(reject);
  });
}

const lockName = (storageId: string) => `remo-sync:${storageId}`;

/** Held by a tab while it backs up. Tabs back up side by side; rejects when [signal] stops the wait. */
export function holdSync(storageId: string, signal: AbortSignal): Promise<() => void> {
  return acquire(lockName(storageId), { mode: "shared", signal });
}

/** Resolves once no tab backs up, and keeps new backups waiting until released. */
export function blockSync(storageId: string): Promise<() => void> {
  return acquire(lockName(storageId), { mode: "exclusive" });
}
