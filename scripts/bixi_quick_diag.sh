#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

OUT=/sdcard/Download/bixi_quick_diag.txt
ROOT=/data/local/tmp/d
: > "$OUT"

echo "=== stock mounts ===" >> "$OUT"
grep -E ' /(odm|vendor|super) ' /proc/mounts >> "$OUT" 2>&1 || true
ls -l /dev/block/by-name 2>&1 | grep -iE 'odm|super|vendor' >> "$OUT" || true
echo "=== stock odm sensor configs ===" >> "$OUT"
ls -la /odm/etc/sensors/config 2>&1 | grep -iE 'hinge|flip|hall|total' >> "$OUT" || true

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED" >> "$OUT"; exit 1; }
echo "=== rootfs probe script ===" >> "$OUT"
ls -la "$ROOT/usr/local/bin/bixi-sensor-probe.sh" >> "$OUT" 2>&1 || true
cat "$ROOT/usr/local/bin/bixi-sensor-probe.sh" >> "$OUT" 2>&1 || true
echo "=== rootfs probe service ===" >> "$OUT"
ls -la "$ROOT/etc/systemd/system/bixi-sensor-probe.service" "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-sensor-probe.service" >> "$OUT" 2>&1 || true
cat "$ROOT/etc/systemd/system/bixi-sensor-probe.service" >> "$OUT" 2>&1 || true
echo "=== rootfs probe output ===" >> "$OUT"
ls -la "$ROOT/var/log/bixi-sensor-probe.txt" >> "$OUT" 2>&1 || true
cat "$ROOT/var/log/bixi-sensor-probe.txt" >> "$OUT" 2>&1 || true
echo "=== rootfs session.conf tail ===" >> "$OUT"
tail -n 20 "$ROOT/etc/denial/session.conf" >> "$OUT" 2>&1 || true
umount "$ROOT"
ls -lh "$OUT"
echo QUICK_DIAG_OK
