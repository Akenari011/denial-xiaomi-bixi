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
for F in /usr/bin/hexagonrpcd /usr/lib/libhexagonrpc.so.0.5 /usr/lib/hexagonrpcd/stock-sensors; do
  if [ -f "$ROOT$F.bak-pre-odm" ]; then cp -a "$ROOT$F.bak-pre-odm" "$ROOT$F"; RESTORED=1; fi
done
if [ "$RESTORED" = "0" ]; then umount "$ROOT"; echo "NO_BACKUPS"; exit 1; fi
sync
umount "$ROOT"
echo "RESTORE_HEXAGONRPCD_OK"
