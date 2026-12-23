---
name: verify-remo
description: "Drive the Remo dev stack (web timeline on :5173, API on :8787) in headless Chrome to prove a user-facing change. Use when a change touches apps/web, apps/api, or the shared timeline model and you need evidence from the real app."
---

# Verify Remo

Remo is an offline-first life-timeline app. This skill drives the **web app** (`apps/web`: React + Vite + Leaflet) the way a user does — import a day, read the timeline, correct it, open places — and records screenshots, DOM text and IndexedDB state as proof.

The API (`apps/api`: Cloudflare Worker + D1 + Better Auth) is started too because the web app is its client, so auth and sync failures show up in the console instead of hiding behind a stub. API-only changes can be proven over HTTP against `:8787` as well.

Android (`apps/android`) and iOS (`apps/ios`) are not driven by this harness. Use `just ios` / `just android` and the platform's own test recipes.

Run every command from the repo root.

## Launch

Prereqs: Node from `.nvmrc` (24.22.1), npm 11/12, `just`, and Chrome. Dependencies and the local env files must exist:

```bash
just setup   # npm ci in apps/api and apps/web; copies .dev.vars/.env from the examples when absent
```

Start the stack:

```bash
.claude/skills/verify-remo/helpers/start.sh
```

It:

1. starts the API with `npm run dev` in `apps/api` (applies local D1 migrations, then `wrangler dev` on **8787**),
2. starts the web app with `npm run dev` in `apps/web` (Vite on **5173**, `strictPort`, so it never drifts to another port),
3. starts headless Chrome with CDP on **9223** and a fresh, empty profile (so IndexedDB starts with no records).

Ready means all three answer: `GET http://localhost:8787/api/v1/health` returns `{"data":{"status":"ok",...}}`, `http://localhost:5173/` serves the app, and `http://127.0.0.1:9223/json/version` answers. The script waits for all of that itself. Logs go to `.verification/evidence/<run-id>/logs/`; PIDs and the Chrome profile go to `.verification/run/` (scratch).

The ports are fixed by the repo, so **two stacks cannot run side by side**. If a port is already owned, `start.sh` refuses and names the PID; never share that instance, because a proof that mutates someone else's browser data is not proof.

Timezone: fixtures are dated in JST. `start.sh` launches Chrome with `TZ=Asia/Tokyo` (override with `VERIFY_TZ`) so a sample lands on the day the fixture names.

Teardown: `.claude/skills/verify-remo/helpers/stop.sh` (see Cleanup).

## Doctor

```bash
.claude/skills/verify-remo/helpers/doctor.sh
```

Read-only. Checks the manifest, that the recorded API/web/Chrome PIDs are alive, API health, that `:5173` serves the app, and that CDP answers with a page target. It also reports when `HEAD` moved since launch: Vite hot-reloads, but restart the stack when you need a proof tied to one commit. Exit code 0 means worth driving. Run it first whenever anything looks off.

## Drive

`helpers/drive` is a thin wrapper around `helpers/drive.mjs`, a dependency-free CDP client (Node's built-in `WebSocket`). Call the wrapper — a variable holding `node <path>` would break under zsh, which does not word-split unquoted variables. One command per call:

| Command | Use |
| --- | --- |
| `goto <url>` | Navigate and wait for `document.readyState === "complete"` |
| `wait-for <selector> [ms]` | Wait until the selector matches (default 30 s) |
| `wait-text <text> [ms]` | Wait until `body.innerText` contains the text |
| `click <selector>` | Click the first match |
| `click-text <text>` | Click the innermost button/label containing the text |
| `type <selector> <text>` | Focus and insert text (React onChange fires) |
| `upload <selector> <file>` | Set a file input's files, which dispatches `change` |
| `eval <expr>` | Evaluate JS in the page, print JSON |
| `count <db> <store>` | Count an IndexedDB store (0 when absent) |
| `text` | Print `body.innerText` |
| `screenshot <path>` | Capture 1280×900 @2x PNG |

The viewport is 1280×900, so the app renders its **desktop layout**: the timeline sheet is already expanded and settings is a full screen.

### Proven journey (fixture → timeline)

```bash
DRV=.claude/skills/verify-remo/helpers/drive
E=.verification/evidence/manual
$DRV goto http://localhost:5173
# First launch in a fresh profile shows a capture intro. Dismiss it (or start recording).
$DRV click-text 'あとで' || true
$DRV wait-for '.map-controls'
$DRV click '[aria-label="設定"]'
$DRV wait-for '.settings-screen'
$DRV upload 'input[aria-label="JSONをインポート"]' shared/fixtures/timeline/remo-timeline-2026-10-13.sample.json
$DRV wait-text '件の記録を読み込みました'
$DRV wait-for '.timeline-list li'
$DRV eval 'document.querySelector(".day-title strong").textContent'        # "10月13日（火）"
$DRV eval 'document.querySelectorAll(".timeline-list li").length'           # 3
$DRV count remo-timeline events                                             # 452
$DRV screenshot "$E/10-13-timeline.png"
```

Importing selects the latest date in the file, so the day switches without touching the picker. The expected timeline for that fixture is in `shared/fixtures/timeline/remo-timeline-2026-10-13.expected.json`: two stays around one movement, `滞在 2`, `3.3 km`. It matches the DOM above.

### Selectors worth keeping

| Surface | Handle |
| --- | --- |
| Settings button / screen | `[aria-label="設定"]` / `.settings-screen` (back: `[aria-label="戻る"]`) |
| JSON import input | `input[aria-label="JSONをインポート"]` (hidden `sr-only`, works with `upload`) |
| Day/all toggle | `[aria-label="地図の表示"] [role="tab"]` with text `日ごと` / `すべて` |
| Day picker | `.day-title input` (`[aria-label="日付を選択"]`), plus `前の日` / `次の日` / `今日` buttons |
| Week strip | `.week-day` (`aria-label` ends with `、記録あり` when the day has records), `[aria-label="前の週"]` / `[aria-label="次の週"]` |
| Stay cover photo | `.stay-cover` (opens the photo list); without a readable image the row falls back to `.photo-thumb` |
| Day sheet / all-places sheet | `section[aria-label="この日の記録"]` / `section[aria-label="滞在した場所"]` |
| Timeline rows | `.timeline-list li`, card `.row-card` (select button `.row-card-select`), focused actions `.row-card-actions button` |
| Corrections section | `.day-corrections`, undo button text `取り消す` |
| Stay places | `.stay-places-header` (expand), `.stay-place-row` (open history) |
| Place history | `[aria-label="訪問履歴"]`; edit icon `場所に名前を付ける` / `場所の名前を変更` |
| Period tabs (all mode) | `[aria-label="期間"] [role="tab"]`: `全期間` / `1年` / `30日` |
| Export dialog | the **last** `[role="dialog"]` (the settings screen is also one), summary `位置 N件 · 写真と動画 M件` |

### Gotchas

- The settings screen itself has `role="dialog"`. When a dialog is stacked on it, take `[...document.querySelectorAll('[role="dialog"]')].at(-1)`.
- `click-text` prefers the innermost match because a `.row-card` contains its action buttons' text; clicking the card would toggle focus instead of applying the action.
- Row actions (`名前を付ける` on an unnamed stay, `この場所の訪問履歴`, `前の滞在とつなげる`, `滞在ではない`) render only while the row is focused. Click `.row-card-select` first. `前の滞在とつなげる` appears only when an earlier stay exists that day.
- Downloads are not captured. Prove export from the dialog's summary counts; add `Browser.setDownloadBehavior` to `drive.mjs` if you need the file itself.
- Headless Chrome grants no geolocation, so recording stays off and the pill reads `記録を停止中`. Emulate coordinates with `Emulation.setGeolocationOverride` if a change needs live capture.
- The stay index for `すべて` is computed in the background; wait for `.stay-place-row` rather than reading it immediately.
- D1 local state in `apps/api/.wrangler/` persists across runs. It only matters for API/auth proofs; browser data does not persist because every run gets a fresh Chrome profile.
- Re-importing the same fixture adds its records again. Restart the stack for a clean baseline instead of stacking imports.

## Evidence

Write proof to `.verification/evidence/<run-id>/` — the run id `start.sh` prints, or `manual` for a hand-driven pass. `stop.sh` never deletes this directory. Capture:

- a screenshot of the state **before** the action and **after** it (not only the final screen),
- `text` dumps or `eval` reads of the exact values that prove the outcome (counts, labels, empty states),
- side effects alongside the screen: `count remo-timeline events`, `count remo-timeline corrections`, API responses,
- the relevant log tail (`logs/web.log`, `logs/api.log`) when the browser console is not enough.

Proof standards: exercise the real user path, not test-only setters or an internal API; capture the action and the resulting state; verify side effects (IndexedDB rows, API data) next to what is visible. Mocks are acceptable only where a production boundary already isolates the external system. Do not trust a mode by its name: check what it actually wrote.

## Cleanup

```bash
.claude/skills/verify-remo/helpers/stop.sh
```

Stops only the PIDs recorded in `.verification/run/manifest` (and their children), waits, then SIGKILLs leftovers. Never kills by process name. It removes `.verification/run` (PIDs, Chrome profile) and leaves `.verification/evidence/` in place. After cleanup, confirm the evidence is still there and the ports are free (`lsof -nP -iTCP:5173 -iTCP:8787 -sTCP:LISTEN`).

Run cleanup after every failed attempt too, so a broken run does not strand ports or processes.

## Helpers

| File | Invocation |
| --- | --- |
| `helpers/start.sh` | `.claude/skills/verify-remo/helpers/start.sh` (idempotent: says "already running") |
| `helpers/doctor.sh` | `.claude/skills/verify-remo/helpers/doctor.sh` |
| `helpers/stop.sh` | `.claude/skills/verify-remo/helpers/stop.sh` |
| `helpers/drive` | `.claude/skills/verify-remo/helpers/drive <command> [args]` |
| `helpers/drive.mjs` | The CDP client behind the wrapper; `node` it directly only when a wrapper path is inconvenient |

## Feature map

`features/README.md` indexes the user-facing features this harness covers, each with the user path, the drive recipe and the end state that proves it. Drive one feature per proof; the map is the maintained list of what else must keep working.
