#!/usr/bin/env bash
# Stop only what helpers/start.sh started. Removes .verification/run (pids,
# Chrome profile) and keeps .verification/evidence.
set -euo pipefail

root=$(cd "$(dirname "$0")/../../../.." && pwd)
run_dir="$root/.verification/run"
manifest="$run_dir/manifest"

if [ ! -f "$manifest" ]; then
  echo "stop: nothing to stop"
  exit 0
fi

pid_of() { sed -n "s/^$1=//p" "$manifest" | head -1; }
alive() { [ -n "${1:-}" ] && kill -0 "$1" 2>/dev/null; }

kill_tree() { # pid signal
  local pid=$1 signal=$2 child
  [ -n "$pid" ] || return 0
  for child in $(pgrep -P "$pid" 2>/dev/null || true); do
    kill_tree "$child" "$signal"
  done
  kill "-$signal" "$pid" 2>/dev/null || true
}

roots=("$(pid_of api_pid)" "$(pid_of web_pid)" "$(pid_of chrome_pid)")
for pid in "${roots[@]}"; do
  kill_tree "$pid" TERM
done

# Give the dev servers and Chrome a moment to exit and release their ports.
for _ in $(seq 1 40); do
  any_alive=0
  for pid in "${roots[@]}"; do alive "$pid" && any_alive=1; done
  [ "$any_alive" = 0 ] && break
  sleep 0.25
done
for pid in "${roots[@]}"; do
  kill_tree "$pid" KILL
done

sleep 0.5
for port in "$(pid_of web_port)" "$(pid_of api_port)" "$(pid_of cdp_port)"; do
  if [ -n "$port" ] && lsof -nP -iTCP:"$port" -sTCP:LISTEN -t >/dev/null 2>&1; then
    echo "stop: warning: port $port is still listening; inspect before reusing it" >&2
  fi
done

evidence=$(pid_of evidence)
rm -rf "$run_dir"
echo "stop: stopped; evidence kept in ${evidence:-.verification/evidence}"
