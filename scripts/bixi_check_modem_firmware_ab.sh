#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }
MA=/data/local/tmp/ma
MB=/data/local/tmp/mb
cleanup() { umount "$MA" 2>/dev/null || true; umount "$MB" 2>/dev/null || true; }
trap cleanup EXIT
cleanup
mkdir -p "$MA" "$MB"
mount -t vfat -o ro /dev/block/by-name/modem_a "$MA" || echo "MOUNT_A_FAILED"
mount -t vfat -o ro /dev/block/by-name/modem_b "$MB" || echo "MOUNT_B_FAILED"
for side in A B; do
  eval R=\$M$side
  echo "=== modem_$side peach ==="
  ls -l "$R/image/peach/amss.bin" "$R/image/peach/amss20.bin" "$R/image/peach/bdwlan.elf" 2>&1 || true
  if [ -d "$R/image/peach" ]; then
    (cd "$R/image/peach" && sha256sum amss.bin amss20.bin bdwlan.elf Data.msc Data20.msc 2>/dev/null || sha256sum * 2>/dev/null | head -n 100)
  fi
done
echo "=== rootfs current firmware ==="
ls -l /data/local/tmp/d/usr/lib/firmware/ath12k/WCN7860/hw2.0/amss.bin 2>&1 || true
echo "MODEM_FIRMWARE_COMPARE_DONE"
