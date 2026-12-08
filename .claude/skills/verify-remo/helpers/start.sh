#!/usr/bin/env bash
# Start the Remo local stack for verification: API (8787), web (5173), headless Chrome
# with CDP on 9223. Writes scratch state to .verification/run and logs to
# .verification/evidence/<run-id>/logs. Stop it with helpers/stop.sh.
set -euo pipefail

root=$(cd "$(dirname "$0")/../../../.." && pwd)
run_dir="$root/.verification/run"
run_id="${VERIFY_RUN:-$(date +%Y%m%d-%H%M%S)}"
evidence="$root/.verification/evidence/$run_id"
web_port=5173
api_port=8787
cdp_port="${VERIFY_CDP_PORT:-9223}"
chrome="${CHROME_BIN:-/Applications/Google Chrome.app/Contents/MacOS/Google Chrome}"

fail() { echo "start: $*" >&2; exit 1; }
listening_pids() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t 2>/dev/null || true; }
alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }

# Reuse an instance this helper already started.
if [ -f "$run_dir/manifest" ]; then
  previous=$(sed -n 's/^run_id=//p' "$run_dir/manifest" | head -1)
  api_pid=$(sed -n 's/^api_pid=//p' "$run_dir/manifest" | head -1)
  if alive "$api_pid"; then
    echo "start: already running (run $previous); reuse it or run helpers/stop.sh"
    exit 0
  fi
  rm -rf "$run_dir"
fi

# The repo fixes 5173 (strictPort) and 8787. Two stacks cannot share them, so a
# foreign listener means a stray instance: stop rather than corrupt a session.
for port in "$web_port" "$api_port"; do
  pids=$(listening_pids "$port")
  [ -z "$pids" ] || fail "port $port is already in use by pid $pids; run helpers/stop.sh or stop that instance"
done
[ -z "$(listening_pids "$cdp_port")" ] || fail "CDP port $cdp_port is already in use; set VERIFY_CDP_PORT to a free port"
[ -x "$chrome" ] || fail "Chrome not found at $chrome; set CHROME_BIN"

[ -x "$root/apps/api/node_modules/.bin/wrangler" ] || fail "apps/api dependencies missing; run: just setup"
[ -x "$root/apps/web/node_modules/.bin/vite" ] || fail "apps/web dependencies missing; run: just setup"

mkdir -p "$run_dir" "$evidence/logs"
head=$(git -C "$root" rev-parse --short HEAD 2>/dev/null || echo unknown)
echo "start: run $run_id (HEAD $head)"
echo "start: evidence $evidence"

# API: applies local D1 migrations, then wrangler dev on 8787.
( cd "$root/apps/api" && nohup npm run dev >"$evidence/logs/api.log" 2>&1 & echo $! >"$run_dir/api.pid" )
# Web: Vite dev server on 5173.
( cd "$root/apps/web" && nohup npm run dev >"$evidence/logs/web.log" 2>&1 & echo $! >"$run_dir/web.pid" )

wait_http() { # url timeout-seconds label
  local url=$1 timeout=$2 label=$3 started=$SECONDS
  until curl -fsS -o /dev/null "$url" 2>/dev/null; do
    if [ $((SECONDS - started)) -ge "$timeout" ]; then
      echo "start: $label did not become ready in ${timeout}s" >&2
      tail -n 40 "$evidence/logs/${label}.log" >&2 2>/dev/null || true
      "$root/.claude/skills/verify-remo/helpers/stop.sh" >/dev/null 2>&1 || true
      exit 1
    fi
    sleep 0.5
  done
}

wait_http "http://localhost:$api_port/api/v1/health" 180 api
wait_http "http://localhost:$web_port/" 120 web
echo "start: api and web are ready"

# The fixtures are dated in JST; the browser's timezone decides which day a
# sample lands on, so pin it unless the caller says otherwise.
TZ="${VERIFY_TZ:-Asia/Tokyo}" "$chrome" \
  --headless=new \
  --disable-gpu \
  --no-first-run \
  --no-default-browser-check \
  --user-data-dir="$run_dir/chrome-profile" \
  --remote-debugging-port="$cdp_port" \
  --window-size=1280,900 \
  about:blank >"$evidence/logs/chrome.log" 2>&1 &
echo $! >"$run_dir/chrome.pid"

cdp_ready=0
for _ in $(seq 1 80); do
  if curl -fsS -o /dev/null "http://127.0.0.1:$cdp_port/json/version" 2>/dev/null; then cdp_ready=1; break; fi
  sleep 0.25
done
[ "$cdp_ready" = 1 ] || { echo "start: Chrome CDP did not start" >&2; "$root/.claude/skills/verify-remo/helpers/stop.sh" >/dev/null 2>&1 || true; exit 1; }

cat >"$run_dir/manifest" <<EOF
run_id=$run_id
head=$head
evidence=$evidence
web_port=$web_port
api_port=$api_port
cdp_port=$cdp_port
api_pid=$(cat "$run_dir/api.pid")
web_pid=$(cat "$run_dir/web.pid")
chrome_pid=$(cat "$run_dir/chrome.pid")
EOF

echo "start: ready"
echo "  web     http://localhost:$web_port"
echo "  api     http://localhost:$api_port/api/v1/health"
echo "  cdp     http://127.0.0.1:$cdp_port"
echo "  drive   .claude/skills/verify-remo/helpers/drive goto http://localhost:$web_port"
