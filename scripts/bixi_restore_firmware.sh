#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/usr/lib/firmware"

echo '=== /vendor/firmware listing (first 40) ==='
ls -la /vendor/firmware 2>&1 | head -n 40

# name|destination relative path under /usr/lib/firmware
MAP='gen80000_sqe.fw|qcom/gen80000_sqe.fw
gen80000_gmu.bin|qcom/gen80000_gmu.bin
gen80000_aqe.fw|qcom/gen80000_aqe.fw
vpu35_4v.mbn|qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn
gen80000_zap.mbn|qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn
gngbtfw20.mbn|qca/gngbtfw20.mbn
gngbtnv20.bin|qca/gngbtnv20.bin
amss.bin|ath12k/WCN7860/hw2.0/amss.bin'

echo "$MAP" | while IFS='|' read -r NAME REL; do
  [ -n "$NAME" ] || continue
  FOUND=0
  for SRC in $(find /vendor /vendor_dlkm /odm /system /system_ext /product /mnt/vendor -maxdepth 9 -type f -name "$NAME" 2>/dev/null | head -n 5); do
    [ -f "$SRC" ] || continue
    FOUND=1
    DST="$ROOT/usr/lib/firmware/$REL"
    mkdir -p "$(dirname "$DST")"
    cp "$SRC" "$DST"
    echo "COPIED $NAME from $SRC -> $REL ($(wc -c < "$DST") bytes)"
  done
  [ "$FOUND" = 1 ] || echo "NOT_FOUND $NAME"
done

chown -R root:root "$ROOT/usr/lib/firmware"
echo '=== rootfs firmware after restore ==='
find "$ROOT/usr/lib/firmware" -type f -printf '%p %s\n' 2>/dev/null | head -n 40
sync
umount "$ROOT"
echo "RESTORE_FIRMWARE_DONE"
