#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

OUT=/sdcard/Download/bixi_hinge_probe.txt
ROOT=/data/local/tmp/d
: > "$OUT"

echo "=== sm8750_default_sensors.json ===" >> "$OUT"
cat /odm/etc/sensors/config/sm8750_default_sensors.json >> "$OUT" 2>&1 || true

echo "=== steinerctl list candidate hinge/flip data types ===" >> "$OUT"
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED" >> "$OUT"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true
timeout 15 chroot "$ROOT" /usr/bin/steinerctl list oem_hinge_angle flip_status sns_oem_hinge_angle sns_flip_status hinge_angle oem_hinge flip hinge >> "$OUT" 2>&1 || echo "LIST_FAILED rc=$?" >> "$OUT"
umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT" 2>/dev/null || true

ls -lh "$OUT"
echo "HINGE_PROBE_OK"
