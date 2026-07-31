#!/usr/bin/env bash
# head-node-setup.sh — export a model directory over NFS to a trusted subnet.
#
#   usage: sudo ./head-node-setup.sh <export-dir> <client-cidr> [rw|ro]
#   e.g.   sudo ./head-node-setup.sh /var/tmp/models 192.168.192.0/24
#
# Idempotent: re-running with the same arguments changes nothing. An existing
# export line for the same directory is left alone and reported, never rewritten
# or duplicated -- /etc/exports is shared state and clobbering it can unmount
# directories other services depend on.
set -euo pipefail

DIR="${1:-}"
CIDR="${2:-}"
MODE="${3:-rw}"

if [ -z "$DIR" ] || [ -z "$CIDR" ]; then
  echo "usage: sudo $0 <export-dir> <client-cidr> [rw|ro]" >&2
  echo "  e.g. sudo $0 /var/tmp/models 192.168.192.0/24" >&2
  exit 64
fi
if [ "$(id -u)" != "0" ]; then
  echo "FATAL: must run as root (exports and systemd need it)." >&2
  exit 1
fi
case "$MODE" in rw|ro) ;; *) echo "FATAL: mode must be rw or ro, got '$MODE'" >&2; exit 64 ;; esac

# --- sanity-check the CIDR. An overly broad export is a real security problem:
# --- no_root_squash means a client root can write as root on this box.
if ! echo "$CIDR" | grep -qE '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$'; then
  echo "FATAL: '$CIDR' is not a CIDR like 192.168.192.0/24." >&2
  exit 64
fi
case "$CIDR" in
  0.0.0.0/0|*/0|*/1|*/2|*/3|*/4|*/5|*/6|*/7)
    echo "REFUSING: '$CIDR' exports to the public internet or a huge range." >&2
    echo "          Use the private fabric subnet your nodes share." >&2
    exit 1 ;;
esac

if [ ! -d "$DIR" ]; then
  echo "FATAL: $DIR does not exist. Create it and put your weights there first." >&2
  exit 1
fi

echo "==> installing nfs-kernel-server"
if ! dpkg -s nfs-kernel-server >/dev/null 2>&1; then
  apt-get update -qq && apt-get install -y nfs-kernel-server
else
  echo "    already installed"
fi

OPTS="${MODE},sync,no_root_squash,no_subtree_check,insecure"
LINE="$DIR ${CIDR}(${OPTS})"

echo "==> configuring /etc/exports"
if grep -qE "^[[:space:]]*${DIR//\//\\/}[[:space:]]" /etc/exports 2>/dev/null; then
  echo "    an export for $DIR already exists -- leaving it untouched:"
  grep -E "^[[:space:]]*${DIR//\//\\/}[[:space:]]" /etc/exports | sed 's/^/      /'
  echo "    (edit /etc/exports by hand if you need to change it)"
else
  cp /etc/exports "/etc/exports.bak.$(date +%s)" 2>/dev/null || true
  echo "$LINE" >> /etc/exports
  echo "    added: $LINE"
fi

echo "==> applying exports"
exportfs -ra

echo "==> enabling services"
systemctl enable --now nfs-server rpcbind >/dev/null 2>&1 || systemctl enable --now nfs-server
systemctl is-active nfs-server | sed 's/^/    nfs-server: /'

echo
echo "==> active exports"
exportfs -v | sed 's/^/    /'

echo
echo "==> exported contents"
du -sh "$DIR" 2>/dev/null | sed 's/^/    /'
ls -1 "$DIR" 2>/dev/null | head -20 | sed 's/^/      /'

# --- firewall note, not an action. Opening ports is the operator's call.
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  echo
  echo "NOTE: ufw is active. NFS needs ports 111 and 2049 open to $CIDR:"
  echo "      sudo ufw allow from ${CIDR} to any port 2049 proto tcp"
  echo "      sudo ufw allow from ${CIDR} to any port 111  proto tcp"
fi

HOSTIP=$(ip -o -4 addr show 2>/dev/null | awk -v c="${CIDR%%/*}" '
  { split($4,a,"/"); split(a[1],ip,"."); split(c,cc,".");
    if (ip[1]==cc[1] && ip[2]==cc[2] && ip[3]==cc[3]) { print a[1]; exit } }')

echo
echo "DONE. On each worker:"
echo "    sudo ./worker-mount.sh ${HOSTIP:-<this-node-ip>} $DIR"
