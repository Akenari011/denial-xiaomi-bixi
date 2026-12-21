#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
DST="$ROOT/usr/lib/firmware/ath12k/WCN7860/hw2.0"
mkdir -p "$DST"
for SRC in /vendor/firmware_mnt/image/peach /vendor/firmware_mnt/image/peach_v2 /vendor/firmware/ath12k/WCN7860/hw2.0; do
  [ -d "$SRC" ] || continue
  echo "COPYING $SRC -> $DST"
  cp -a "$SRC"/. "$DST"/
done
chown -R root:root "$ROOT/usr/lib/firmware/ath12k"
echo '=== rootfs ath12k files ==='
find "$DST" -maxdepth 1 -type f -printf '%f %s\n' | sort | head -n 80
echo '=== count ==='
find "$DST" -maxdepth 1 -type f | wc -l
sync
umount "$ROOT"
echo "RESTORE_WIFI_FIRMWARE_DONE"
