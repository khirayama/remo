#!/usr/bin/env bash
# Read-only check: is the running Remo verification stack worth driving?
# Exit 0 only when every check passes.
set -uo pipefail

root=$(cd "$(dirname "$0")/../../../.." && pwd)
run_dir="$root/.verification/run"
manifest="$run_dir/manifest"
status=0

say() { printf '%-5s %s\n' "$1" "$2"; }

if [ ! -f "$manifest" ]; then
  say FAIL "no run found; start it with .claude/skills/verify-remo/helpers/start.sh"
  exit 1
fi

pid_of() { sed -n "s/^$1=//p" "$manifest" | head -1; }
port=$(pid_of web_port); api_port=$(pid_of api_port); cdp_port=$(pid_of cdp_port)
run_id=$(pid_of run_id); recorded_head=$(pid_of head)

say ok "run $run_id"
current_head=$(git -C "$root" rev-parse --short HEAD 2>/dev/null || echo unknown)
if [ "$current_head" = "$recorded_head" ]; then
  say ok "HEAD $current_head"
else
  say WARN "HEAD moved $recorded_head -> $current_head; Vite reloads, but restart the stack for a clean proof"
fi

for name in api web chrome; do
  pid=$(pid_of "${name}_pid")
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
    say ok "$name process $pid"
  else
    say FAIL "$name process is not running"
    status=1
  fi
done

health=$(curl -fsS "http://localhost:$api_port/api/v1/health" 2>/dev/null || true)
case "$health" in
  *'"status":"ok"'*) say ok "api health $health" ;;
  *) say FAIL "api health unavailable at :$api_port"; status=1 ;;
esac

page=$(curl -fsS "http://localhost:$port/" 2>/dev/null || true)
case "$page" in
  *'<div id="root">'*) say ok "web serves the app at :$port" ;;
  *) say FAIL "web does not serve the app at :$port"; status=1 ;;
esac

if curl -fsS -o /dev/null "http://127.0.0.1:$cdp_port/json/version" 2>/dev/null; then
  targets=$(curl -fsS "http://127.0.0.1:$cdp_port/json/list" 2>/dev/null | grep -c '"type": *"page"' || true)
  say ok "chrome CDP on :$cdp_port ($targets page target(s))"
else
  say FAIL "chrome CDP is not answering on :$cdp_port"
  status=1
fi

exit "$status"
