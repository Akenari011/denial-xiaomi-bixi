#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_wifi_firmware_check.txt
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
: > "$OUT"
echo '=== Droidloom disable state ===' >> "$OUT"
ls -l "$ROOT/home/a/.config/systemd/user/graphical-session.target.wants/" >> "$OUT" 2>&1
echo '=== Slot B peach source ===' >> "$OUT"
ls -l /vendor/firmware_mnt/image/peach 2>&1 | head -n 120 >> "$OUT"
echo '=== rootfs ath12k ===' >> "$OUT"
DST="$ROOT/usr/lib/firmware/ath12k/WCN7860/hw2.0"
ls -l "$DST" 2>&1 | head -n 120 >> "$OUT"
echo '=== compare peach vs rootfs ===' >> "$OUT"
for SRC in /vendor/firmware_mnt/image/peach/*; do
  [ -f "$SRC" ] || continue
  N=$(basename "$SRC")
  D="$DST/$N"
  if [ ! -f "$D" ]; then echo "MISSING $N" >> "$OUT"; continue; fi
  S1=$(wc -c < "$SRC"); S2=$(wc -c < "$D")
  if [ "$S1" != "$S2" ]; then echo "SIZE_DIFF $N $S1 $S2" >> "$OUT"; continue; fi
  H1=$(sha256sum "$SRC" | awk '{print $1}'); H2=$(sha256sum "$D" | awk '{print $1}')
  if [ "$H1" != "$H2" ]; then echo "HASH_DIFF $N $H1 $H2" >> "$OUT"; else echo "OK $N" >> "$OUT"; fi
done
echo '=== other firmware dirs ===' >> "$OUT"
find "$ROOT/usr/lib/firmware" -maxdepth 3 -type f -printf '%p %s\n' >> "$OUT" 2>&1
umount "$ROOT"
echo "WIFI_FIRMWARE_CHECK $OUT"
