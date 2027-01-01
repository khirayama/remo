set dotenv-load := false
set shell := ["zsh", "-cu"]

mod web 'apps/web'
mod api 'apps/api'
mod ios 'apps/ios'
mod android 'apps/android'

# Lists the recipes
default:
    @just --list --list-submodules

# Installs the dependencies and copies the example settings when absent
setup:
    just api setup
    just web setup

# Starts the API and web dev servers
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

# Verifies every module
check:
    just api check
    just web check
    just ios check
    just android check

# Runs the automated tests of every module
test:
    just api test
    just web test
    just ios test
    just android test

# Checks the dependencies for known vulnerabilities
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

# Releases the version of the newest CHANGELOG.md entry from the working tree,
# uncommitted changes included. The apps are built before anything is deployed,
# so a signing or build error stops the release while production is untouched.
# They are uploaded after the API, which must already accept what the new apps
# send. The build number is the UTC time as YYDDDHHMM (year, day of year, time):
# it rises with each release and stays below Google Play's versionCode limit.

# Checks, deploys web and API, and uploads iOS to TestFlight and Android to Play closed testing
release version='' build='':
    #!/usr/bin/env zsh
    set -euo pipefail

    version="{{ version }}"
    if [[ -z $version ]]; then
      version=$(sed -nE 's/^## \[([0-9]+\.[0-9]+\.[0-9]+)\].*/\1/p' CHANGELOG.md | head -n 1)
    fi
    if [[ ! $version =~ '^[0-9]+\.[0-9]+\.[0-9]+$' ]]; then
      echo "No version: add a [x.y.z] entry to CHANGELOG.md or pass one." >&2
      exit 1
    fi
    if git rev-parse -q --verify "refs/tags/v$version" >/dev/null; then
      echo "v$version is already tagged. Add a new CHANGELOG.md entry first." >&2
      exit 1
    fi
    source=$(git rev-parse --short HEAD)
    tag_hint="Tag it:"
    if [[ -n $(git status --porcelain) ]]; then
      source+=" with uncommitted changes"
      tag_hint="Commit what was released, then tag it:"
    fi
    build="{{ build }}"
    if [[ -z $build ]]; then
      build=$(date -u +%y%j%H%M)
    fi

    echo "Releasing $version (build $build) from $source"
    just ios preflight
    just android preflight
    just check
    just ios archive "$version" "$build"
    just android bundle "$version" "$build"
    just deploy
    just android upload
    just ios upload
    echo "Released $version (build $build). $tag_hint git tag v$version && git push origin v$version"

# Summarizes how a JSON export was recorded (fixes, holes, capture diagnostics).
[no-cd]
export-report file:
    python3 "{{ justfile_directory() }}/scripts/analyze-export.py" "{{ file }}"
