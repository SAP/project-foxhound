#!/bin/bash
# Post-merge pipeline for a Playwright/Firefox update, meant to run detached:
#   build -> build-js -> playwright -> quick -> wpt-ab -> full
# Build stages stop the pipeline on failure; test stages record and continue.
# Usage: playwright-update-pipeline.sh [--out DIR] [--from STAGE] [--to STAGE] [--clobber] [--detach]
set -u
. "$(dirname "$(readlink -f "$0")")/common.sh"
SCRIPTS=$SRC/taint/scripts

STAGES="build build-js playwright quick wpt-ab full"
OUT=
FROM=build
TO=full
CLOBBER=
DETACH=
ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=$(realpath -m "$2"); shift 2;;
    --from) FROM=$2; shift 2;;
    --to) TO=$2; shift 2;;
    --clobber) CLOBBER=1; shift;;
    --detach) DETACH=1; shift;;
    -h|--help) sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; echo "Stages: $STAGES"; exit 0;;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac
done
for s in "$FROM" "$TO"; do
  [[ " $STAGES " == *" $s "* ]] || { echo "unknown stage: $s (stages: $STAGES)" >&2; exit 2; }
done
OUT=${OUT:-$SRC/artifacts/pipeline-$(date +%Y%m%d-%H%M%S)}
mkdir -p "$OUT"

if [ -n "$DETACH" ] && [ -z "${FH_DETACHED:-}" ]; then
  filtered=()
  skip=
  for a in "${ARGS[@]}"; do
    if [ -n "$skip" ]; then skip=; continue; fi
    case "$a" in
      --detach) ;;
      --out) skip=1;;
      *) filtered+=("$a");;
    esac
  done
  pid=$(detach "$OUT/runner.log" "$0" --out "$OUT" "${filtered[@]}")
  echo "$pid" > "$OUT/pid"
  echo "detached as PID $pid; status: $OUT/status"
  exit 0
fi

ST=$OUT/status
log() { status_log "$ST" "$@"; }

stage_build() {
  load_versions || return 1
  local have
  have=$(rustc --version | cut -d' ' -f2)
  [ "$have" = "$RUST_VERSION" ] || log "WARNING: rustc is $have but .PLAYWRIGHT_VERSION wants $RUST_VERSION (rustup override set $RUST_VERSION)"
  if [ -n "$CLOBBER" ]; then
    ./mach --no-interactive clobber > "$OUT/clobber.log" 2>&1 || return 1
  fi
  ./mach build > "$OUT/build.log" 2>&1
}

stage_build-js() {
  MOZCONFIG=$SRC/taintfox_mozconfig_spidermonkey ./mach build > "$OUT/build-js.log" 2>&1
}

stage_playwright() {
  "$SCRIPTS/foxhound-tests.sh" --out "$OUT/tests" playwright
}

stage_quick() {
  "$SCRIPTS/foxhound-tests.sh" --out "$OUT/tests" quick
}

stage_wpt-ab() {
  "$SCRIPTS/wpt-ab.sh" --out "$OUT/wpt-ab"
}

stage_full() {
  "$SCRIPTS/foxhound-tests.sh" --out "$OUT/tests" jstests jit-test jstestbrowser
}

# Everything runs from main() so bash parses it in full up front: editing
# this file while a detached run is in flight cannot derail that run.
main() {
  cd "$SRC" || exit 1
  log "start: HEAD $(git rev-parse --short HEAD) ($(git rev-parse --abbrev-ref HEAD)), stages $FROM..$TO"
  running=
  for s in $STAGES; do
    [ "$s" = "$FROM" ] && running=1
    [ -n "$running" ] || continue
    log "[$s] start"
    "stage_$s"
    rc=$?
    log "[$s] exit=$rc"
    if [ $rc -ne 0 ] && [[ "$s" == build* ]]; then
      log "STOPPED: fix $s, then rerun with --from $s"
      exit $rc
    fi
    [ "$s" = "$TO" ] && break
  done
  log "DONE"
}

main
exit
