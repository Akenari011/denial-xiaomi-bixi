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

RESTORED=0
if [ -f "$ROOT/usr/bin/deniald.bak-pre-075" ]; then
  cp -a "$ROOT/usr/bin/deniald.bak-pre-075" "$ROOT/usr/bin/deniald"
  RESTORED=1
fi
if [ -f "$ROOT/usr/bin/steinerd.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/bin/steinerd.bak-pre-lid" "$ROOT/usr/bin/steinerd"
  RESTORED=1
fi
if [ -f "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid" "$ROOT/usr/lib/systemd/system/steinerd.service"
  RESTORED=1
fi
rm -f "$ROOT/etc/modules-load.d/uinput.conf"
if [ "$RESTORED" = "0" ]; then
  umount "$ROOT"
  echo "NO_BACKUPS"
  exit 1
fi
sync
umount "$ROOT"
echo "RESTORE_USERSPACE_OK"
