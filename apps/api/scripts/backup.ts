// Saves a D1 database as SQL through `cf d1 raw`: `node scripts/backup.ts <file> [--local]`.
//
// `cf` has no D1 export, so this reads every table page by page and writes the same kind of
// file (`sqlite3 new.db < file` restores it). Time Travel bookmarks taken before and after show
// whether anything was written meanwhile; if so, the pages may not belong together and the read
// starts over. The file only appears under its final name after it has been restored into a
// scratch database and every table has the expected number of rows.
import { spawnSync } from "node:child_process";
import { closeSync, existsSync, openSync, readFileSync, renameSync, rmSync, statSync, writeSync } from "node:fs";
import path from "node:path";
import { DatabaseSync } from "node:sqlite";

const PRODUCTION_ID = "22479f90-3b69-4a78-94cc-d947ad555d53";
const LOCAL_ID = "00000000-0000-4000-8000-000000000000";
/** Rough size of the SQL fetched per request. */
const PAGE_BYTES = 3_000_000;
/** D1 refuses longer statements, so such a row cannot be restored with `cf d1 query`. */
const D1_STATEMENT_BYTES = 100_000;
const ATTEMPTS = 3;

const apiRoot = path.resolve(import.meta.dirname, "..");
const args = process.argv.slice(2);
const local = args.includes("--local");
const [file] = args.filter((arg) => arg !== "--local");
if (!file) throw new Error("Usage: node scripts/backup.ts <file> [--local]");
if (existsSync(file)) throw new Error(`${file} already exists; choose another name.`);

type Row = Record<string, string | number | null>;
interface Table {
  name: string;
  sql: string;
  rows: number;
}

function cf(command: string[]): string {
  const result = spawnSync(path.join(apiRoot, "node_modules/.bin/cf"), command, {
    cwd: apiRoot,
    encoding: "utf8",
    maxBuffer: 1024 * 1024 * 1024,
  });
  if (result.status !== 0) {
    throw new Error(`cf ${command.slice(0, 3).join(" ")} failed: ${result.stderr || result.error}`);
  }
  return result.stdout;
}

// `cf d1 raw` rather than `query`: only `raw` also works on the local database.
function query(sql: string): Row[] {
  const target = local ? [LOCAL_ID, "--local"] : [PRODUCTION_ID];
  const [result] = JSON.parse(cf(["d1", "raw", ...target, `--sql=${sql}`])) as {
    results: { columns: string[]; rows: Row[string][][] };
  }[];
  if (!result) throw new Error("D1 returned no result.");
  const { columns, rows } = result.results;
  return rows.map((row) => Object.fromEntries(columns.map((column, index) => [column, row[index] ?? null])));
}

/** Changes whenever the database is written to. The local database has no Time Travel. */
function bookmark(): string | null {
  if (local) return null;
  return (JSON.parse(cf(["d1", "time-travel", "get-bookmark", PRODUCTION_ID])) as { bookmark: string }).bookmark;
}

const name = (value: string) => `"${value.replaceAll('"', '""')}"`;
const text = (value: string) => `'${value.replaceAll("'", "''")}'`;

/** Writes one INSERT per row and returns the number of rows. */
function dumpTable(table: string, sql: string, write: (statement: string) => void): number {
  const columns = query(`SELECT name, pk, hidden FROM pragma_table_xinfo(${text(table)}) ORDER BY cid`);
  const stored = columns.filter((column) => column.hidden === 0).map((column) => String(column.name));
  const key = /\bWITHOUT\s+ROWID\b/i.test(sql)
    ? columns.filter((column) => Number(column.pk) > 0).sort((a, b) => Number(a.pk) - Number(b.pk)).map((column) => name(String(column.name)))
    : ["rowid"];
  const from = name(table);
  // quote() keeps the exact value of every type; numbers would lose digits in JSON.
  const values = stored.map((column) => `quote(${name(column)})`).join(` || ',' || `);
  const insert = `INSERT INTO ${from} (${stored.map(name).join(",")}) VALUES(`;
  const [size] = query(`SELECT count(*) AS count, coalesce(avg(length(${values})), 0) AS average FROM ${from}`);
  const limit = Math.max(1, Math.min(20_000, Math.floor(PAGE_BYTES / (Number(size?.average) + 100))));
  const keys = key.map((column, index) => `quote(${column}) AS k${index}`).join(", ");

  let rows = 0;
  let after = "";
  for (;;) {
    const page = query(`SELECT ${values} AS row_values, ${keys} FROM ${from} ${after} ORDER BY ${key.join(", ")} LIMIT ${limit}`);
    for (const row of page) write(`${insert}${row.row_values});`);
    rows += page.length;
    const last = page.at(-1);
    if (!last || page.length < limit) return rows;
    after = `WHERE (${key.join(", ")}) > (${key.map((_, index) => last[`k${index}`]).join(", ")})`;
  }
}

function dump(target: string): { tables: Table[]; longStatements: number } {
  // Tables first; indexes and triggers after the rows, so that no trigger fires on restore.
  const schema = query(
    "SELECT type, name, sql FROM sqlite_master WHERE sql IS NOT NULL AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND name NOT LIKE '\\_cf\\_%' ESCAPE '\\' ORDER BY type <> 'table', rowid",
  ).map((row) => ({ type: String(row.type), name: String(row.name), sql: String(row.sql) }));
  const virtual = schema.find((entry) => /^CREATE\s+VIRTUAL\b/i.test(entry.sql));
  if (virtual) throw new Error(`Virtual table ${virtual.name} is not supported.`);

  const output = openSync(target, "wx", 0o600);
  let longStatements = 0;
  const write = (statement: string) => {
    if (Buffer.byteLength(statement) > D1_STATEMENT_BYTES) longStatements += 1;
    writeSync(output, `${statement}\n`);
  };
  try {
    write("PRAGMA defer_foreign_keys=TRUE;");
    const tables: Table[] = [];
    for (const entry of schema.filter(({ type }) => type === "table")) {
      write(`${entry.sql};`);
      tables.push({ ...entry, rows: dumpTable(entry.name, entry.sql, write) });
    }
    if (query("SELECT 1 FROM sqlite_master WHERE name = 'sqlite_sequence'").length > 0) {
      write("DELETE FROM sqlite_sequence;");
      dumpTable("sqlite_sequence", "", write);
    }
    for (const entry of schema.filter(({ type }) => type !== "table")) write(`${entry.sql};`);
    return { tables, longStatements };
  } finally {
    closeSync(output);
  }
}

/** Restores the file into memory and compares the row counts. */
function verify(target: string, tables: Table[]) {
  const restored = new DatabaseSync(":memory:", { enableForeignKeyConstraints: false });
  restored.exec(readFileSync(target, "utf8"));
  for (const table of tables) {
    const row = restored.prepare(`SELECT count(*) AS count FROM ${name(table.name)}`).get();
    if (row?.count !== table.rows) {
      throw new Error(`${table.name}: ${row?.count} of ${table.rows} rows were restored.`);
    }
  }
  const check = restored.prepare("PRAGMA integrity_check").get();
  if (check?.integrity_check !== "ok") throw new Error(`integrity_check: ${check?.integrity_check}`);
  const broken = restored.prepare("PRAGMA foreign_key_check").all().length;
  if (broken > 0) console.warn(`Warning: ${broken} rows reference a missing row.`);
  restored.close();
}

const partial = `${file}.partial`;
try {
  for (let attempt = 1; ; attempt += 1) {
    rmSync(partial, { force: true });
    const before = bookmark();
    const { tables, longStatements } = dump(partial);
    if (bookmark() !== before) {
      if (attempt === ATTEMPTS) throw new Error("The database kept changing while it was read. Try again later.");
      console.warn("The database changed while it was read; starting over.");
      continue;
    }
    verify(partial, tables);
    renameSync(partial, file);
    const rows = tables.reduce((total, table) => total + table.rows, 0);
    console.log(`Saved ${tables.length} tables, ${rows} rows, ${(statSync(file).size / 1e6).toFixed(1)} MB to ${file}`);
    if (longStatements > 0) {
      console.log(`${longStatements} statements exceed D1's 100 KB limit; restore those with bound parameters.`);
    }
    if (before) {
      console.log(`Undo in place (30 days): npx cf d1 time-travel restore ${PRODUCTION_ID} --bookmark ${before}`);
    }
    break;
  }
} finally {
  rmSync(partial, { force: true });
}
