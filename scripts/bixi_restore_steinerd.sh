#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

if [ ! -f "$ROOT/usr/bin/steinerd.bak-pre-lid" ]; then
  umount "$ROOT"
  echo "NO_STEINERD_BACKUP"
  exit 1
fi
cp -a "$ROOT/usr/bin/steinerd.bak-pre-lid" "$ROOT/usr/bin/steinerd"
if [ -f "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid" "$ROOT/usr/lib/systemd/system/steinerd.service"
fi
rm -f "$ROOT/etc/modules-load.d/uinput.conf"
sync
umount "$ROOT"
echo "RESTORE_STEINERD_OK"
