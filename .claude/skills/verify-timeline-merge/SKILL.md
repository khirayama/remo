---
name: verify-timeline-merge
description: "Property-based verification of the download merge in apps/web/src/timeline-db.ts (applyRemoteChanges). Use when a change touches sync/merge semantics, updatedAt tie-breaking, tombstones, pending deletes, or the backup download path."
---

# Verify the timeline download merge

`applyRemoteChanges` decides what a device keeps when a backup download disagrees with the local copy: which record wins, which deletion propagates, and what a retried download does. A bug here silently loses an edit or resurrects a deletion — exactly the case hand-written tests sample only a few times.

This check generates local records, backup records and deletions over the whole input space it models and asserts four rules against the **real function** (no hand model). It runs on `fake-indexeddb`, the same way the existing storage tests do, and takes under a second.

The tool is [fast-check](https://fast-check.dev) 5.0.1 (exact version in `apps/web/package.json` and the lockfile), used with the repo's own Vitest. Why not a verifier: TypeScript has no practical code-level verifier here, and this is a deterministic data-structure invariant rather than a concurrency property, so generated inputs against the real code answer the question at the lowest cost.

## Run it

```bash
cd apps/web && npx vitest run src/timeline-merge.properties.test.ts
```

A pass is 4 passing tests. On a failure fast-check prints the seed, the shrunk counterexample and the failing assertion. Re-run the same case with:

```bash
cd apps/web && MERGE_SEED=<seed> npx vitest run src/timeline-merge.properties.test.ts
```

(The test reads `MERGE_SEED` and passes it to `fc.assert`; without it the seed is random.)

(From the repo root, `just check` also runs it as part of `npm test`.)

## What is verified

Properties, in the code's words (comments in the test file quote the same rules):

| # | Property | Guards |
| --- | --- | --- |
| P1 | A backup record replaces the local copy **iff** its `updatedAt` is strictly newer. Equal timestamps keep the local copy. | `applyRemoteChanges` event loop, `>=` guard |
| P2 | A backup deletion removes the local copy **iff** the local edit is not strictly newer (`updatedAt <= deletedAt`). | `applyRemoteChanges` deletion loop, `>` guard |
| P3 | Applying the same download twice leaves identical state, and the second call reports `{ changed: false, removedIds: [] }`. | Both loops; a retry must not re-dirty records or re-report removals |
| P4 | A record with a queued local deletion is never resurrected by a backup copy, however new. | the `pendingDelete` early return |

The server contract the model respects: `apps/api/src/lib/life-events.ts` `addEventRow` sends a tombstoned row only in `deletions`, never also in `events`. A download therefore never names one id as both, and the generator keeps ids disjoint. Ties are biased so they occur often; uniform random timestamps almost never produce the case the guards decide.

## Coverage record

Last confirmed: **2026-12-25**, on top of commit `953ace3` (working tree also contained the epoch guard: a download of an older epoch than the stored one is refused with `SyncStoppedError`, which `life-api.test.ts` covers).

| Verified code | File |
| --- | --- |
| `applyRemoteChanges` (events adopt/skip, deletion propagate/keep, pending-delete guard, changed/removedIds reporting) | `apps/web/src/timeline-db.ts` |
| Server download contract the generator assumes (`addEventRow`) | `apps/api/src/lib/life-events.ts` |

Not covered: the upload path (`loadDirtyEvents`, `markEventsSynced`), corrections/places/sleep merge, cross-tab concurrency, and the API's own SQL merge. Those have their own example tests (`life-log.test.ts`, `life-events-db.test.ts`).

## Keeping it true

- When the merge or the download contract changes, re-read `applyRemoteChanges` against the table above, run the check, and only then move the sync commit and date forward. A stale sync commit is the signal that this verification may describe an older function.
- Model a new invariant as a new `it(...)` here. Keep generators tied to the real contract (disjoint event/deletion ids); do not add cases the server cannot send.
- A failing property is a finding, not a model bug, unless the counterexample violates the server contract above. Report the counterexample as a sequence of local/remote/deletion values with the timestamps that decide it. Do not weaken a property or edit `timeline-db.ts` to make the check pass unless the user asks for the fix.

## Telling a real bug from a modeling error

1. Reproduce the counterexample in the test's terms: local `updatedAt`, remote `updatedAt` / `deletedAt`, and whether a pending deletion existed.
2. Check which guard should fire by reading the function's comment: newer backup wins, a deletion propagates unless edited after it, a queued local deletion wins.
3. If the code and the comment disagree, that is a finding. If the generator produced a state the server cannot produce (an id in both `events` and `deletions`, or a deletion for a record the download never had), fix the generator, not the property.
