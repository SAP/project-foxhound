#!/bin/bash
# After an upstream merge, lists files whose Foxhound/taint line count went
# down. Git cannot follow code that upstream moved to another file, so such
# instrumentation silently disappears in a clean merge; this finds candidates.
# Usage: check-dropped-instrumentation.sh <old-upstream> <pre-merge-foxhound> [<merged>]
set -u
. "$(dirname "$(readlink -f "$0")")/common.sh"

[ $# -ge 2 ] || { sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
OLD=$1
PRE=$2
POST=${3:-HEAD}
PATTERN='foxhound|taint'

cd "$SRC" || exit 1
git diff --numstat "$OLD" "$PRE" -- . ':!taint' ':!.claude' ':!.agents' |
  while read -r added removed f; do
    [ "$added" = - ] && continue
    before=$(git show "$PRE:$f" 2>/dev/null | grep -ciE "$PATTERN")
    if ! git cat-file -e "$POST:$f" 2>/dev/null; then
      echo "deleted upstream ($before taint lines): $f"
      continue
    fi
    after=$(git show "$POST:$f" | grep -ciE "$PATTERN")
    [ "$after" -lt "$before" ] && echo "$before -> $after: $f"
  done
exit 0
