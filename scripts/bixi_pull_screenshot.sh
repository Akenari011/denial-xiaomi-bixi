#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_screenshot.png
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
NEWEST=$(find "$ROOT/home/a" -maxdepth 4 -type f -name 'Screenshot-*.png' 2>/dev/null | sort | tail -n 1)
if [ -z "$NEWEST" ]; then
  echo NO_SCREENSHOT
  umount "$ROOT"
  exit 1
fi
ls -l "$NEWEST"
SZ=$(wc -c < "$NEWEST" | tr -d ' ')
echo "NEWEST_SIZE $SZ"
[ "$SZ" != "0" ] || echo "SCREENSHOT_EMPTY $NEWEST"
cp "$NEWEST" "$OUT"
ls -l "$OUT"
echo "PULL_SCREENSHOT_OK $OUT"
umount "$ROOT"
