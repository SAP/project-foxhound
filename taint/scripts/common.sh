# Shared helpers for the Foxhound maintenance scripts in taint/scripts/.
# Source it; it sets SRC (checkout root), OBJDIR and WPT_DIRS.

SRC=$(git -C "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" rev-parse --show-toplevel)

_objdir_from_mozconfig() {
  local cfg=${MOZCONFIG:-$SRC/.mozconfig} dir
  dir=$(grep -v '^#' "$cfg" 2>/dev/null | grep -o 'MOZ_OBJDIR=@TOPSRCDIR@/[^ ]*' | tail -1 | cut -d/ -f2-)
  echo "$SRC/${dir:-obj-tf-release}"
}
OBJDIR=${OBJDIR:-$(_objdir_from_mozconfig)}

# Taint-relevant WPT directories; override with WPT_DIRS="..." in the environment.
WPT_DIRS=${WPT_DIRS:-"dom domparsing encoding url xhr fetch trusted-types IndexedDB webmessaging workers websockets FileAPI streams js html"}

# Loads PLAYWRIGHT_VERSION, RUST_VERSION, FIREFOX_VERSION and FIREFOX_UPSTREAM_COMMIT.
load_versions() {
  pushd "$SRC" > /dev/null || return 1
  . ./.PLAYWRIGHT_VERSION
  popd > /dev/null || return 1
}

# status_log FILE MSG...: append a timestamped line to a status file.
status_log() {
  local f=$1; shift
  echo "$(date -Is) $*" >> "$f"
}

# detach LOGFILE CMD...: run CMD in a new session immune to SIGHUP so it survives
# the SSH session ending. Prints the PID.
detach() {
  local log=$1; shift
  FH_DETACHED=1 setsid nohup "$@" > "$log" 2>&1 < /dev/null &
  echo $!
}
