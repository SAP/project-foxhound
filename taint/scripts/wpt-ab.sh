#!/bin/bash
# WPT A/B run: stock Firefox at FIREFOX_UPSTREAM_COMMIT vs this Foxhound build.
# Builds the stock tree if needed, runs both, diffs with dockerfiles/wpt-compare.py,
# reruns the differing tests with retries, then repeats the survivors 5x serially
# and tallies every iteration per test and subtest.
# Usage: wpt-ab.sh [--out DIR] [--stock-tree DIR] [--full] [--processes N] [--detach]
set -u
. "$(dirname "$(readlink -f "$0")")/common.sh"

OUT=
STOCK=$(dirname "$SRC")/foxhound-vanilla
FULL=
DETACH=
PROCESSES=16
ARGS=("$@")
while [ $# -gt 0 ]; do
  case "$1" in
    --out) OUT=$(realpath -m "$2"); shift 2;;
    --stock-tree) STOCK=$(realpath -m "$2"); shift 2;;
    --full) FULL=1; shift;;
    --processes) PROCESSES=$2; shift 2;;
    --detach) DETACH=1; shift;;
    -h|--help)
      sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//'
      echo "  --full: all test types except wdspec/aamtest instead of WPT_DIRS (~3.5h)"
      exit 0;;
    *) echo "unknown argument: $1" >&2; exit 2;;
  esac
done
OUT=${OUT:-$SRC/artifacts/wpt-ab-$(date +%Y%m%d-%H%M%S)}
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

load_versions || exit 1
FOXHOUND_BIN=$OBJDIR/dist/bin/foxhound
STOCK_BIN=$STOCK/obj-ff-release/dist/bin/firefox
STAMP=$STOCK/obj-ff-release/.foxhound-stock-commit

if [ -n "$FULL" ]; then
  SELECT=(--test-types testharness reftest crashtest print-reftest test262)
else
  SELECT=($WPT_DIRS)
fi

prepare_stock() {
  if [ ! -d "$STOCK" ]; then
    log "creating stock worktree $STOCK at $FIREFOX_UPSTREAM_COMMIT"
    git -C "$SRC" worktree add --detach "$STOCK" "$FIREFOX_UPSTREAM_COMMIT" || return 1
  elif [ "$(git -C "$STOCK" rev-parse HEAD)" != "$FIREFOX_UPSTREAM_COMMIT" ]; then
    [ -z "$(git -C "$STOCK" status --porcelain --untracked-files=no)" ] || { log "ABORT: $STOCK has local changes"; return 1; }
    log "moving stock tree to $FIREFOX_UPSTREAM_COMMIT"
    git -C "$STOCK" checkout --detach "$FIREFOX_UPSTREAM_COMMIT" || return 1
  fi
  grep -vE 'with-branding|with-app-name|MOZ_APP_NAME|enable-taint|MOZ_OBJDIR' "$SRC/.mozconfig" > "$STOCK/.mozconfig"
  echo 'mk_add_options MOZ_OBJDIR=@TOPSRCDIR@/obj-ff-release' >> "$STOCK/.mozconfig"
  if [ -x "$STOCK_BIN" ] && [ "$(cat "$STAMP" 2>/dev/null)" = "$FIREFOX_UPSTREAM_COMMIT" ]; then
    log "stock build up to date"
    return 0
  fi
  if [ -d "$STOCK/obj-ff-release" ]; then
    # A different commit usually means a merge-day CLOBBER, which mach refuses
    # to build over.
    log "clobbering stock objdir (built for another commit)"
    (cd "$STOCK" && ./mach --no-interactive clobber > "$OUT/stock-clobber.log" 2>&1) || { log "ABORT: stock clobber failed"; return 1; }
  fi
  log "building stock tree (log: $OUT/stock-build.log)"
  (cd "$STOCK" && ./mach build > "$OUT/stock-build.log" 2>&1) || { log "ABORT: stock build failed"; return 1; }
  echo "$FIREFOX_UPSTREAM_COMMIT" > "$STAMP"
  log "stock build done"
}

wpt() {
  local tag=$1 tree=$2; shift 2
  log "[$tag] start"
  (cd "$tree" && ./mach wpt --headless --no-pause-after-test \
    --log-wptreport "$OUT/$tag.json" \
    --log-mach-level=warning --log-mach - "$@" > "$OUT/$tag.log" 2>&1)
  log "[$tag] exit=$?"
}

compare() {
  python3 "$SRC/dockerfiles/wpt-compare.py" "$OUT/$1-stock.json" "$OUT/$1-tainted.json" \
    --json "$OUT/$1-diff.json" --include-list "$OUT/$1-include.txt" > "$OUT/$1-diff.txt" 2>&1
  log "[compare $1] $(sed -n 3p "$OUT/$1-diff.txt")"
}

# --repeat writes one JSON object per iteration and wpt-compare.py only sees the
# last one, so tally every iteration per test and per subtest instead.
tally() {
  python3 - "$OUT/repeat-stock.json" "$OUT/repeat-tainted.json" > "$OUT/repeat-tally.txt" <<'EOF'
import json, sys, collections
res = []
for p in sys.argv[1:]:
    c = collections.defaultdict(collections.Counter)
    for line in open(p):
        for r in json.loads(line)["results"]:
            c[r["test"]][r["status"]] += 1
            for s in r.get("subtests", []):
                c[r["test"] + " :: " + s["name"]][s["status"]] += 1
    res.append(c)
for t in sorted(set(res[0]) | set(res[1])):
    s, f = dict(res[0][t]), dict(res[1][t])
    if s == f:
        continue
    flag = "SAME-DIST" if set(s) & set(f) else "DIVERGES"
    print(f"{flag:9} {t}\n    stock={s}\n    tainted={f}")
EOF
  log "[tally] $(grep -c '^DIVERGES' "$OUT/repeat-tally.txt") tests/subtests with disjoint status sets"
}

# Everything runs from main() so bash parses it in full up front: editing
# this file while a detached run is in flight cannot derail that run.
main() {
  log "start: foxhound HEAD $(git -C "$SRC" rev-parse --short HEAD), stock $FIREFOX_UPSTREAM_COMMIT, selection: ${SELECT[*]}"
  prepare_stock || exit 1
  for b in "$FOXHOUND_BIN" "$STOCK_BIN"; do
    "$b" --version > /dev/null 2>&1 || { log "ABORT: $b missing or broken"; exit 1; }
  done

  wpt main-stock   "$STOCK" --processes "$PROCESSES" --retry-unexpected 1 "${SELECT[@]}"
  wpt main-tainted "$SRC"   --processes "$PROCESSES" --retry-unexpected 1 "${SELECT[@]}"
  compare main

  if [ -s "$OUT/main-include.txt" ]; then
    wpt rerun-stock   "$STOCK" --processes 4 --retry-unexpected 3 --include-file "$OUT/main-include.txt"
    wpt rerun-tainted "$SRC"   --processes 4 --retry-unexpected 3 --include-file "$OUT/main-include.txt"
    compare rerun
    if [ -s "$OUT/rerun-include.txt" ]; then
      wpt repeat-stock   "$STOCK" --processes 1 --repeat 5 --include-file "$OUT/rerun-include.txt"
      wpt repeat-tainted "$SRC"   --processes 1 --repeat 5 --include-file "$OUT/rerun-include.txt"
      tally
    fi
  fi
  log "DONE"
}

main
exit
