#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
F="$ROOT/etc/denial/session.conf"
if [ -f "$F.bak-debug" ]; then
  cp -a "$F.bak-debug" "$F"
  rm -f "$F.bak-debug"
  echo "DENIAL_DEBUG_DISABLED"
else
  echo "NO_DEBUG_BACKUP"
fi
sync
umount "$ROOT"
