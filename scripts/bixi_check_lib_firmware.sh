#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
echo '=== /lib and firmware ==='
ls -ld "$ROOT/lib" "$ROOT/lib/firmware" "$ROOT/usr/lib/firmware" 2>&1 || true
readlink "$ROOT/lib" 2>&1 || true
if [ -d "$ROOT/lib" ] && [ ! -L "$ROOT/lib" ] && [ ! -e "$ROOT/lib/firmware" ]; then
  ln -s /usr/lib/firmware "$ROOT/lib/firmware"
  echo 'CREATED /lib/firmware -> /usr/lib/firmware'
fi
echo '=== kernel firmware search target check ==='
ls -l "$ROOT/lib/firmware/ath12k/WCN7860/hw2.0/amss.bin" 2>&1 || true
ls -l "$ROOT/usr/lib/firmware/ath12k/WCN7860/hw2.0/amss.bin" 2>&1 || true
sync
umount "$ROOT"
echo "LIB_FIRMWARE_CHECK_DONE"
