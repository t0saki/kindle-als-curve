#!/bin/sh
# Copy alscurve to a jailbroken Kindle over SSH (KOReader's SSH server listens on port 2222).
#   ./deploy.sh <host> [port]          copy files only
#   ./deploy.sh <host> [port] apply    copy files and install the curve
set -eu

[ $# -ge 1 ] || { echo "usage: $0 <kindle-host> [port] [apply]" >&2; exit 2; }
HOST=$1
PORT=${2:-2222}
ACTION=${3:-}
HERE=$(cd "$(dirname "$0")" && pwd)
SSH="ssh -p $PORT -o ConnectTimeout=8 root@$HOST"

# Dropbear on the Kindle has no sftp server, so stream tarballs instead of scp.
# An existing curve.conf on the device is kept (it may have been edited or learned there).
COPYFILE_DISABLE=1 tar -C "$HERE/device" -cf - alscurve.sh curve.conf | $SSH '
    mkdir -p /mnt/us/alscurve/incoming && tar -C /mnt/us/alscurve/incoming -xf - &&
    cd /mnt/us/alscurve && mv incoming/alscurve.sh . &&
    cp incoming/curve.conf curve.default.conf &&
    { [ -f curve.conf ] || mv incoming/curve.conf .; } && rm -rf incoming'
echo "script copied to /mnt/us/alscurve"

if $SSH '[ -d /mnt/us/koreader/plugins ]'; then
    COPYFILE_DISABLE=1 tar -C "$HERE/koplugin" -cf - alscurve.koplugin | $SSH 'tar -C /mnt/us/koreader/plugins -xf -'
    echo "plugin copied (restart KOReader to load it)"
else
    echo "KOReader not found, plugin skipped"
fi

if [ "$ACTION" = apply ]; then
    $SSH 'sh /mnt/us/alscurve/alscurve.sh apply'
fi
