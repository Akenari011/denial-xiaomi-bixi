#!/system/bin/sh
# Capture lid / fold hall sensor events on Xiaomi MIX Flip 2 (bixi)
# Run as root, then CLOSE and OPEN the flip cover within 12 seconds.

set -u

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: Please run as root: su -c sh $0" >&2
  exit 1
fi

OUT="/sdcard/Download/bixi-stage0/lid_capture.txt"
mkdir -p /sdcard/Download/bixi-stage0

{
  echo "=== Input device list ==="
  cat /proc/bus/input/devices 2>/dev/null || true
  echo ""
  echo "=== Extcon / Switch / Hall sysfs ==="
  for p in /sys/class/extcon/* /sys/class/switch/* /sys/devices/platform/*hall* /sys/devices/platform/*lid*; do
    [ -e "$p" ] || continue
    echo "PATH: $p"
    ls -la "$p" 2>/dev/null || true
    cat "$p/state" 2>/dev/null || true
  done
  echo ""
  echo "=== getevent -lt (12s window) ==="
} > "$OUT"

echo "Recording input events for 12 seconds..."
echo ">>> Please CLOSE the cover now, wait 2 seconds, then OPEN it again! <<<"
timeout 12 getevent -lt >> "$OUT" 2>&1 || true

echo "Saved lid event log to: $OUT"
