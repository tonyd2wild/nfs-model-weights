#!/usr/bin/env bash
# verify.sh — preflight check that a model is actually readable on THIS node.
#
#   usage: ./verify.sh <model-dir> [--min-shards N] [--quiet]
#   e.g.   ./verify.sh /var/tmp/models/deepseek-v4-flash-0731
#
# Exit codes:
#   0  weights present and readable
#   1  not readable / not present / mount is stale
#  64  bad usage
#
# CALL THIS FROM YOUR LAUNCHER, ON EVERY NODE, ON EVERY LAUNCH.
#
# Why it matters: when an NFS mount is missing, a serving stack does not say
# "mount missing". The model path stops looking like a directory and starts
# looking like a HuggingFace repo id, so you get a Hub validation error on the
# worker while the head node hangs ~10 minutes at distributed init waiting for a
# rank that already died. Ten seconds of checking replaces that entirely.
set -uo pipefail

DIR="${1:-}"
MIN_SHARDS=1
QUIET=0
shift 1 2>/dev/null || true
while [ $# -gt 0 ]; do
  case "$1" in
    --min-shards) MIN_SHARDS="${2:-1}"; shift 2 ;;
    --quiet) QUIET=1; shift ;;
    *) echo "unknown option: $1" >&2; exit 64 ;;
  esac
done

[ -z "$DIR" ] && { echo "usage: $0 <model-dir> [--min-shards N] [--quiet]" >&2; exit 64; }
say() { [ "$QUIET" = "1" ] || echo "$@"; }
fail() {
  echo "FATAL: $1" >&2
  [ -n "${2:-}" ] && echo "       $2" >&2
  exit 1
}

say "==> checking $DIR on $(hostname)"

# 1. Directory exists. A stale NFS handle can make this fail with EIO rather
#    than ENOENT, so report what we actually saw.
if [ ! -d "$DIR" ]; then
  if ls "$DIR" 2>&1 | grep -qi "stale\|Input/output error"; then
    fail "stale NFS handle at $DIR" \
         "The head node restarted its export. Remount: sudo umount -l '$DIR' && sudo mount '$DIR'"
  fi
  fail "$DIR does not exist or is not a directory on $(hostname)." \
       "If this is a worker, the NFS mount has dropped. See docs/FAILURE-MODES.md."
fi

# 2. If it sits on NFS, confirm the transport is actually alive. A directory can
#    exist as an empty local dir where a mount *should* be -- which reads as
#    "present but empty" and is the most deceptive version of this failure.
FSTYPE=$(stat -f -c %T "$DIR" 2>/dev/null || echo unknown)
say "    filesystem: $FSTYPE"
if [ "$FSTYPE" = "nfs" ]; then
  MP=$(findmnt -n -o TARGET --target "$DIR" 2>/dev/null | head -1)
  SRC=$(findmnt -n -o SOURCE --target "$DIR" 2>/dev/null | head -1)
  say "    mounted from: ${SRC:-?} at ${MP:-?}"
  if ! timeout 10 ls "$DIR" >/dev/null 2>&1; then
    fail "NFS mount at $DIR is hung (ls timed out after 10s)." \
         "Head node down or unreachable. With a 'hard' mount this blocks by design."
  fi
fi

# 3. config.json — the file every loader reads first.
if [ ! -r "$DIR/config.json" ]; then
  fail "$DIR/config.json missing or unreadable." \
       "Directory is present but the weights are not. Wrong path, or an empty dir shadowing the mount."
fi

# 4. Shards present and non-zero.
SHARDS=$(find "$DIR" -maxdepth 1 -name '*.safetensors' 2>/dev/null | wc -l | tr -d ' ')
BINS=$(find "$DIR" -maxdepth 1 -name '*.bin' 2>/dev/null | wc -l | tr -d ' ')
TOTAL=$((SHARDS + BINS))
say "    weight files: ${SHARDS} safetensors, ${BINS} bin"
[ "$TOTAL" -lt "$MIN_SHARDS" ] && \
  fail "found $TOTAL weight files, expected at least $MIN_SHARDS." \
       "A partial rsync or an interrupted download leaves a directory that looks valid."

# 5. Actually read bytes. Presence in a directory listing does not prove the
#    data is reachable -- this is the check that catches a half-dead mount.
FIRST=$(find "$DIR" -maxdepth 1 -name '*.safetensors' -o -maxdepth 1 -name '*.bin' 2>/dev/null | head -1)
if [ -n "$FIRST" ]; then
  if ! timeout 20 dd if="$FIRST" of=/dev/null bs=1M count=1 >/dev/null 2>&1; then
    fail "cannot read bytes from $(basename "$FIRST")." \
         "The mount is listed but not serving data. Remount on this node."
  fi
  say "    read test: OK ($(basename "$FIRST"))"
fi

SIZE=$(du -sh "$DIR" 2>/dev/null | cut -f1)
say "    total size: ${SIZE:-unknown}"
say "==> OK: $DIR is readable on $(hostname)"
exit 0
