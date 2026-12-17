#!/system/bin/sh
# Pure read-only inventory of bt_firmware, modem_firmware, odm/etc, persist, and ADSP sensors.
# Safe to run on stock Android with SukiSU root.

set -u
OUT="${1:-/sdcard/Download/bixi-stage0/extra_fw_and_sensors.txt}"
mkdir -p "$(dirname "$OUT")"

{
  echo "=== /vendor/bt_firmware ==="
  ls -laR /vendor/bt_firmware 2>&1
  echo "=== /vendor/modem_firmware ==="
  ls -laR /vendor/modem_firmware 2>&1
  echo "=== /odm/etc ==="
  ls -laR /odm/etc 2>&1
  echo "=== /mnt/vendor/persist (max depth 4) ==="
  find /mnt/vendor/persist -maxdepth 4 2>&1
  echo "=== ADSP sensorservice list ==="
  dumpsys sensorservice 2>/dev/null | head -n 120 || true
} > "$OUT"

chmod 644 "$OUT"
echo "Saved: $OUT"
