set dotenv-load := false
set shell := ["zsh", "-cu"]

mod web 'apps/web'
mod api 'apps/api'
mod ios 'apps/ios'
mod android 'apps/android'

default:
    @just --list --list-submodules

setup:
    just api setup
    just web setup

dev:
    #!/usr/bin/env zsh
    set -eu
    pids=()
    trap 'kill $pids 2>/dev/null; wait' EXIT INT TERM
    just api dev &
    pids+=($!)
    just web dev &
    pids+=($!)
    wait

check:
    just api check
    just web check
    just ios check
    just android check

audit:
    #!/usr/bin/env zsh
    audit_status=0
    for module in api web; do
      just $module audit || audit_status=1
    done
    exit "$audit_status"

# The web Worker proxies /api/* to the API, which expects same-site session
# cookies, so the web app goes first.

# Deploys the web app, then the API
deploy:
    just web deploy
    just api deploy

# Summarizes how a JSON export was recorded (fixes, holes, capture diagnostics).
[no-cd]
export-report file:
    python3 "{{ justfile_directory() }}/scripts/analyze-export.py" "{{ file }}"
