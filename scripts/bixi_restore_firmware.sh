#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

echo '=== rootfs /usr/lib/firmware ==='
ls -ld "$ROOT/usr/lib/firmware" 2>&1 || true
if [ -L "$ROOT/usr/lib/firmware" ]; then
  echo "firmware symlink -> $(readlink "$ROOT/usr/lib/firmware")"
  mv "$ROOT/usr/lib/firmware" "$ROOT/usr/lib/firmware.symlink-bak" || true
  mkdir -p "$ROOT/usr/lib/firmware"
fi
mkdir -p "$ROOT/usr/lib/firmware"

echo '=== sources on Slot B ==='
for D in /vendor/firmware /vendor/firmware_mnt/image /odm/firmware /system/vendor/firmware; do
  [ -d "$D" ] && echo "DIR $D"
done

FILES="qcom/gen80000_sqe.fw qcom/gen80000_gmu.bin qcom/gen80000_aqe.fw qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn qca/gngbtfw20.mbn qca/gngbtnv20.bin ath12k/WCN7860/hw2.0/amss.bin"
for REL in $FILES; do
  FOUND=0
  for BASE in /vendor/firmware /vendor/firmware_mnt/image /odm/firmware /system/vendor/firmware; do
    SRC="$BASE/$REL"
    [ -f "$SRC" ] || continue
    FOUND=1
    DST="$ROOT/usr/lib/firmware/$REL"
    mkdir -p "$(dirname "$DST")"
    if [ ! -f "$DST" ] || [ "$(wc -c < "$SRC")" != "$(wc -c < "$DST")" ]; then
      cp "$SRC" "$DST"
      echo "COPIED $REL from $SRC"
    else
      echo "OK $REL"
    fi
  done
  [ "$FOUND" = 1 ] || echo "SOURCE_MISSING $REL"
done

chown -R root:root "$ROOT/usr/lib/firmware"
sync
umount "$ROOT"
echo "RESTORE_FIRMWARE_DONE"
