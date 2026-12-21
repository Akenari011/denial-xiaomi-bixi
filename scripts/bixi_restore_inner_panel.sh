#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
F="$ROOT/home/a/.local/state/denial/outputs.conf"
[ -f "$F.bak-inner" ] || { umount "$ROOT"; echo "NO_INNER_BACKUP"; exit 1; }
cp -a "$F.bak-inner" "$F"
sync
umount "$ROOT"
echo "RESTORE_INNER_PANEL_OK"
