#!/system/bin/sh
# Read-only: find tzsc* on modem/vendor partitions and check qrtr service info.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi_tzsc_loc.txt
{
  echo "=== find tzsc* ==="
  ls -la /vendor/firmware_mnt/image/tzsc* /vendor/modem_firmware/image/tzsc* 2>&1 || true
  MA=/data/local/tmp/ma
  umount "$MA" 2>/dev/null || true
  mkdir -p "$MA"
  if mount -t vfat -o ro /dev/block/by-name/modem_a "$MA" 2>/dev/null; then
    ls -la "$MA"/image/tzsc* "$MA"/image/feat* "$MA"/image/sp_lic* 2>&1 || true
    umount "$MA" 2>/dev/null || true
  fi
  echo "=== /vendor/etc/ssg/ta_config.json ==="
  cat /vendor/etc/ssg/ta_config.json 2>&1 || true
  echo "=== /vendor/lib64/*mink* / *qsee* ==="
  ls -la /vendor/lib64/*qsee* /vendor/lib64/*ssg* 2>&1 || true
} > "$OUT"
echo "SAVED=$OUT ($(wc -c < "$OUT") bytes)"
