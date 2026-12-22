#!/system/bin/sh
# Read-only recon for Qualcomm Smart Transmit / PFM / QWES / featenabler on Slot B.
# Saves metadata (sizes, init .rc lines, daemon names, QRTR/QMI strings) to
# /sdcard/Download/bixi_pfm_recon.txt. Never modifies anything.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi_pfm_recon.txt
{
  echo "=== 1. /mnt/vendor/persist/data/pfm ==="
  ls -la /mnt/vendor/persist/data/pfm/ /mnt/vendor/persist/data/pfm/licenses/ 2>&1 || true
  echo "--- storage.txt ---"
  cat /mnt/vendor/persist/data/pfm/storage.txt 2>&1 || true
  echo "--- .pfm.inst strings (first 12 per file) ---"
  for f in /mnt/vendor/persist/data/pfm/licenses/*.pfm.inst; do
    [ -f "$f" ] || continue
    echo "FILE: $f ($(wc -c < "$f") bytes)"
    strings "$f" 2>/dev/null | grep -iE "feature|license|smart|tx|sar|sm8750|modem|qti|qualcomm|uuid|version|202" | head -n 12 || true
  done
  echo "=== 2. /vendor/etc/init rc files for featenabler / pfm / qwes / ssgqmig / spu / qmipriod ==="
  grep -rn -iE "featenabler|pfm|qwes|ssgqmig|sp_license|spuservice|qmipriod|smart.?tx|rtsar" /vendor/etc/init/ /odm/etc/init/ 2>/dev/null | head -n 80 || true
  echo "=== 3. Running / installed vendor binaries ==="
  ls -la /vendor/bin/qwes* /vendor/bin/ssgqmig* /vendor/bin/qmipriod* /vendor/bin/featenabler* /vendor/bin/spu* /vendor/bin/pfm* 2>&1 || true
  echo "=== 4. QRTR / QMI / TEE / sp_license references in /vendor/firmware_mnt/image ==="
  ls -lh /vendor/firmware_mnt/image/featenabler* /vendor/firmware_mnt/image/sp_license* 2>&1 || true
  echo "=== 5. Denial rootfs: check qrtr-lookup / qcom_qseecom / tee devices ==="
  ROOT=/data/local/tmp/d
  umount "$ROOT" 2>/dev/null || true
  mkdir -p "$ROOT"
  if mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" 2>/dev/null; then
    echo "--- latest boot qrtr / tee / qseecom / pfm lines ---"
    mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
    mount --bind /dev "$ROOT/dev" 2>/dev/null || true
    mount --bind /proc "$ROOT/proc" 2>/dev/null || true
    mount --bind /sys "$ROOT/sys" 2>/dev/null || true
    chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 -k --no-pager 2>&1 | grep -iE "qseecom|qtee|tzmem|spu|pfm|license|featenabler|qrtr" | head -n 40 || true
    umount "$ROOT/sys" 2>/dev/null || true
    umount "$ROOT/proc" 2>/dev/null || true
    umount "$ROOT/dev" 2>/dev/null || true
    umount "$ROOT" 2>/dev/null || true
  fi
} > "$OUT"
echo "RECON_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
