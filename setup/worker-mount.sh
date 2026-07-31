#!/usr/bin/env bash
# worker-mount.sh — mount the head node's model directory read-only on a worker.
#
#   usage: sudo ./worker-mount.sh <head-ip> <dir> [--persist] [--vers=3|4.2]
#   e.g.   sudo ./worker-mount.sh 192.168.192.1 /var/tmp/models --persist
#
# --persist adds an /etc/fstab entry so the mount survives a reboot. Without it
# the mount is ephemeral -- and a silently missing mount is the single most
# common cause of a failed multi-node launch. See docs/FAILURE-MODES.md.
#
# The mount path is deliberately the SAME on the worker as on the head: vLLM
# passes one model path string to every rank, so the path must resolve
# identically everywhere.
set -euo pipefail

HEAD="${1:-}"
DIR="${2:-}"
PERSIST=0
VERS=""

shift 2 2>/dev/null || true
for a in "$@"; do
  case "$a" in
    --persist) PERSIST=1 ;;
    --vers=*)  VERS="${a#--vers=}" ;;
    *) echo "unknown option: $a" >&2; exit 64 ;;
  esac
done

if [ -z "$HEAD" ] || [ -z "$DIR" ]; then
  echo "usage: sudo $0 <head-ip> <dir> [--persist] [--vers=3|4.2]" >&2
  exit 64
fi
if [ "$(id -u)" != "0" ]; then
  echo "FATAL: must run as root." >&2
  exit 1
fi

# ro   : a worker never writes weights; prevents corrupting the shared copy.
# hard : on head-node hiccup, block and retry instead of returning I/O errors
#        mid-load. A soft mount surfaces as random corrupt-weight errors, which
#        is far harder to diagnose than a hang.
# rsize/wsize 1M : large sequential reads; the default is much smaller and
#        materially slows a 150 GB+ checkpoint load.
OPTS="ro,hard,proto=tcp,rsize=1048576,wsize=1048576,timeo=600,retrans=2"
[ -n "$VERS" ] && OPTS="${OPTS},vers=${VERS}"

echo "==> installing nfs-common"
if ! dpkg -s nfs-common >/dev/null 2>&1; then
  apt-get update -qq && apt-get install -y nfs-common
else
  echo "    already installed"
fi

echo "==> reachability check"
if ! ping -c 1 -W 3 "$HEAD" >/dev/null 2>&1; then
  echo "FATAL: cannot reach head node $HEAD." >&2
  exit 1
fi
echo "    $HEAD reachable"

if command -v showmount >/dev/null 2>&1; then
  if ! showmount -e "$HEAD" 2>/dev/null | sed 's/^/    /'; then
    echo "WARN: showmount failed. The head may export only NFSv4 (which does not"
    echo "      answer showmount), or a firewall is blocking port 111. Continuing."
  fi
fi

mkdir -p "$DIR"

if mountpoint -q "$DIR"; then
  echo "==> $DIR is already a mountpoint:"
  findmnt -n "$DIR" | sed 's/^/    /'
else
  echo "==> mounting ${HEAD}:${DIR} -> ${DIR}"
  mount -t nfs -o "$OPTS" "${HEAD}:${DIR}" "$DIR"
  echo "    mounted"
fi

if [ "$PERSIST" = "1" ]; then
  echo "==> persisting to /etc/fstab"
  # _netdev                 : wait for network before attempting
  # x-systemd.automount     : mount on first access, so a head node that is
  #                           still booting cannot block this node's boot
  # x-systemd.mount-timeout : bound the wait instead of hanging forever
  FSTAB="${HEAD}:${DIR} ${DIR} nfs ${OPTS},_netdev,x-systemd.automount,x-systemd.mount-timeout=30 0 0"
  if grep -qF "${HEAD}:${DIR} ${DIR} " /etc/fstab 2>/dev/null; then
    echo "    entry already present, leaving it alone"
  else
    cp /etc/fstab "/etc/fstab.bak.$(date +%s)"
    echo "$FSTAB" >> /etc/fstab
    echo "    added (backup of previous fstab saved alongside)"
    systemctl daemon-reload 2>/dev/null || true
  fi
else
  echo
  echo "NOTE: this mount is EPHEMERAL and will be gone after a reboot."
  echo "      Re-run with --persist to add an fstab entry."
fi

echo
echo "==> verifying"
if [ -r "$DIR" ] && ls "$DIR" >/dev/null 2>&1; then
  echo "    readable, $(ls -1 "$DIR" 2>/dev/null | wc -l) entries"
  df -h "$DIR" | tail -1 | sed 's/^/    /'
else
  echo "FATAL: $DIR mounted but not readable." >&2
  exit 1
fi

echo
echo "DONE. Verify a specific model before launching:"
echo "    ./verify.sh $DIR/<model-dir>"
