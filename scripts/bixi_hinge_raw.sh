#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

OUT=/sdcard/Download/bixi_hinge_raw.txt
ROOT=/data/local/tmp/d
: > "$OUT"

umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true

echo ">>> 3 秒后开始记录 hinge_angle，请在这 10 秒内：合盖 -> 等 2 秒 -> 开盖 <<<"
sleep 3
echo "=== raw hinge_angle ===" >> "$OUT"
timeout 15 chroot "$ROOT" /usr/bin/steinerctl raw hinge_angle >> "$OUT" 2>&1 || echo "RAW_HINGE_FAILED rc=$?" >> "$OUT"

echo ">>> 3 秒后开始记录 flip_status，请在这 10 秒内：合盖 -> 等 2 秒 -> 开盖 <<<"
sleep 3
echo "=== raw flip_status ===" >> "$OUT"
timeout 15 chroot "$ROOT" /usr/bin/steinerctl raw flip_status >> "$OUT" 2>&1 || echo "RAW_FLIP_FAILED rc=$?" >> "$OUT"

umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT" 2>/dev/null || true

ls -lh "$OUT"
echo "HINGE_RAW_OK"
