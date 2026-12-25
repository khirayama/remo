// Server timestamps are taken inside SQLite rather than from the Worker clock.
// D1 executes writes serially on one primary, so the sync cursor order follows
// commit order instead of the order in which Workers happened to read clocks.
export const DB_NOW_MS = "CAST(ROUND((julianday('now') - 2440587.5) * 86400000) AS INTEGER)";
