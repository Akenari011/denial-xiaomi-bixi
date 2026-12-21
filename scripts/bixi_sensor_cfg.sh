#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

OUT=/sdcard/Download/bixi_sensor_cfg.txt
: > "$OUT"
echo "=== sensor config dirs ===" >> "$OUT"
ls -la /odm/etc/sensors/config 2>/dev/null >> "$OUT" || true
ls -la /vendor/etc/sensors/config 2>/dev/null >> "$OUT" || true
ls -la /mnt/vendor/persist/sensors/registry 2>/dev/null >> "$OUT" || true

for F in /odm/etc/sensors/config/sns_oem_hinge_angle.json /odm/etc/sensors/config/sns_flip_status.json; do
  echo "===== $F =====" >> "$OUT"
  cat "$F" >> "$OUT" 2>&1 || true
done

echo "=== grep hinge/flip/hall/angle in configs ===" >> "$OUT"
grep -RIn -iE 'hinge|flip|soft_hall|hall|angle' /odm/etc/sensors/config /vendor/etc/sensors/config 2>/dev/null | head -n 300 >> "$OUT" || true

echo "=== try steinerctl list via chroot (stock ADSP) ===" >> "$OUT"
ROOT=/data/local/tmp/d
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
if mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" 2>/dev/null; then
  mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
  mount --bind /dev "$ROOT/dev" 2>/dev/null || true
  mount --bind /proc "$ROOT/proc" 2>/dev/null || true
  mount --bind /sys "$ROOT/sys" 2>/dev/null || true
  timeout 12 chroot "$ROOT" /usr/bin/steinerctl list >> "$OUT" 2>&1 || echo "STEINERCTL_LIST_FAILED rc=$?" >> "$OUT"
  umount "$ROOT/sys" 2>/dev/null || true
  umount "$ROOT/proc" 2>/dev/null || true
  umount "$ROOT/dev" 2>/dev/null || true
  umount "$ROOT" 2>/dev/null || true
else
  echo "MOUNT_FAILED" >> "$OUT"
fi

ls -lh "$OUT"
echo "SENSOR_CFG_OK"
