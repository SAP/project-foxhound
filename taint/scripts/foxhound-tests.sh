#!/bin/bash
# Runs Foxhound test suites against the current build, one log per suite.
# Usage: foxhound-tests.sh [--out DIR] [--detach] [--processes N] <suite|group>...
# See --help for the suites. Used by .claude/skills/foxhound-playwright-update.
set -u
. "$(dirname "$(readlink -f "$0")")/common.sh"

ALL_SUITES="playwright gtest taint-mochitest jstests-taint jsapi jstests jit-test jstestbrowser wpt"
QUICK="gtest taint-mochitest jstests-taint jsapi"
FULL="playwright $QUICK jstests jit-test jstestbrowser wpt"

# jsapi-tests known to fail on Foxhound: its larger inline string storage
# (NUM_INLINE_CHARS_* in js/src/vm/StringType.h) keeps these strings inline.
JSAPI_KNOWN_FAILURES="testStringBuffersLatin1|testExternalStringsUTF8"

usage() {
  cat <<EOF
Usage: $0 [--out DIR] [--detach] [--processes N] <suite|group>...

Suites: $ALL_SUITES
Groups: quick = $QUICK
        full  = $FULL

  --out DIR      log directory (default: artifacts/tests-<timestamp>)
  --detach       run in a new session that survives logout; poll DIR/status
  --processes N  parallelism for wpt (default 16)

Each suite logs to DIR/<suite>.log. DIR/status gets one line per suite and
DONE at the end; DIR/summary.txt has the exit code and TEST-UNEXPECTED count.
Environment: OBJDIR, WPT_DIRS, PLAYWRIGHT_DIR override the defaults.
EOF
}

OUT=
DETACH=
PROCESSES=16
SUITES=()
ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=$(realpath -m "$2"); shift 2;;
    --detach) DETACH=1; shift;;
    --processes) PROCESSES=$2; shift 2;;
    -h|--help) usage; exit 0;;
    quick) SUITES+=($QUICK); shift;;
    full) SUITES+=($FULL); shift;;
    *)
      [[ " $ALL_SUITES " == *" $1 "* ]] || { echo "unknown suite: $1" >&2; usage >&2; exit 2; }
      SUITES+=("$1"); shift;;
  esac
done
[ ${#SUITES[@]} -gt 0 ] || { usage >&2; exit 2; }
OUT=${OUT:-$SRC/artifacts/tests-$(date +%Y%m%d-%H%M%S)}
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
SUMMARY=$OUT/summary.txt

suite_playwright() {
  load_versions || return 1
  local pw=${PLAYWRIGHT_DIR:-$(dirname "$SRC")/playwright}
  [ -d "$pw" ] || git clone https://github.com/microsoft/playwright.git "$pw" || return 1
  git -C "$pw" fetch --tags origin || return 1
  # Extract instead of checking out, so concurrent runs and build.sh's
  # checkout of the shared clone do not interfere.
  local patches=$OUT/playwright-$PLAYWRIGHT_VERSION base
  rm -rf "$patches" && mkdir -p "$patches" || return 1
  git -C "$pw" archive "$PLAYWRIGHT_VERSION" browser_patches/firefox | tar -x -C "$patches" || return 1
  patches=$patches/browser_patches/firefox
  base=$(grep '^BASE_REVISION=' "$patches/UPSTREAM_CONFIG.sh" | cut -d'"' -f2)
  echo "Playwright $PLAYWRIGHT_VERSION expects Firefox $base; .PLAYWRIGHT_VERSION has $FIREFOX_UPSTREAM_COMMIT"
  [ "$base" = "$FIREFOX_UPSTREAM_COMMIT" ] || { echo "TEST-UNEXPECTED-FAIL | playwright | base revision mismatch"; return 1; }
  git apply --check --verbose --whitespace=nowarn --recount "$patches"/patches/*
}

suite_gtest() {
  ./mach gtest 'StringTaint.*:TaintFlow.*:TaintList.*:TaintSerialization.*'
}

suite_taint-mochitest() {
  ./mach mochitest --headless taint/test/mochitest
}

suite_jstests-taint() {
  [ -x "$OBJDIR/dist/bin/js" ] || { echo "no JS shell in $OBJDIR/dist/bin (needs --enable-js-shell)"; return 1; }
  ./mach jstests --tinderbox --jitflags=all non262/taint
}

suite_jsapi() {
  ./mach jsapi-tests
  local rc=$? unexpected
  unexpected=$(grep '^TEST-UNEXPECTED-FAIL' "$OUT/jsapi.log" | grep -vE "^TEST-UNEXPECTED-FAIL \| ($JSAPI_KNOWN_FAILURES) \|")
  echo "jsapi-tests exit=$rc; known failures ignored: $JSAPI_KNOWN_FAILURES"
  if [ -n "$unexpected" ]; then
    echo "$(echo "$unexpected" | wc -l) failures beyond the known list, see the FAIL lines above"
    return 1
  fi
  grep -qE '^(Passed: ran [0-9]+ tests\.|[0-9]+ unexpected failures?\.)$' "$OUT/jsapi.log"
}

suite_jstests() {
  ./mach jstests --tinderbox
}

suite_jit-test() {
  ./mach jit-test
}

suite_jstestbrowser() {
  ./mach jstestbrowser --headless
}

suite_wpt() {
  ./mach wpt --headless --no-pause-after-test \
    --processes "$PROCESSES" --retry-unexpected 1 \
    --log-wptreport "$OUT/wpt.json" \
    --log-mach-level=warning --log-mach - \
    $WPT_DIRS
}

# Everything runs from main() so bash parses it in full up front: editing
# this file while a detached run is in flight cannot derail that run.
main() {
  cd "$SRC" || exit 1
  local failed=0
  status_log "$ST" "start: HEAD $(git rev-parse --short HEAD), objdir $OBJDIR, suites: ${SUITES[*]}"
  for s in "${SUITES[@]}"; do
    status_log "$ST" "[$s] start"
    "suite_$s" >> "$OUT/$s.log" 2>&1
    rc=$?
    [ $rc -eq 0 ] || failed=1
    n=$(grep -c 'TEST-UNEXPECTED-' "$OUT/$s.log")
    status_log "$ST" "[$s] exit=$rc unexpected=$n"
    printf '%-16s exit=%-3s TEST-UNEXPECTED=%s\n' "$s" "$rc" "$n" >> "$SUMMARY"
  done
  status_log "$ST" "DONE"
  return $failed
}

main
exit
