#!/system/bin/sh
# Pure read-only Hall / Lid GPIO 209 polarity survey for Xiaomi MIX Flip 2 (bixi).
# Safe to run on stock Android with SukiSU root (no writes, no flashing, no slot changes).

set -u
OUT="${1:-/sdcard/Download/bixi-stage0/hall_gpio209_check.txt}"
mkdir -p "$(dirname "$OUT")"

read_gpio209() {
  if [ -r /sys/kernel/debug/gpio ]; then
    grep -E "gpio-209\b|gpio209\b" /sys/kernel/debug/gpio || echo "gpio209 not listed in debug/gpio"
  elif [ -r /sys/class/gpio/gpio209/value ]; then
    echo "sysfs value: $(cat /sys/class/gpio/gpio209/value)"
  else
    echo "debugfs gpio unreadable"
  fi
}

{
  echo "=== Xiaomi MIX Flip 2 Hall GPIO 209 Polarity Survey ==="
  date
  echo "--- Step 1: Lid OPEN baseline ---"
  read_gpio209
  echo "Please close the lid within 5 seconds..." >&2
  sleep 5
  echo "--- Step 2: Lid CLOSED sample (+5s) ---"
  read_gpio209
  echo "Please open the lid within 5 seconds..." >&2
  sleep 5
  echo "--- Step 3: Lid RE-OPENED sample (+10s) ---"
  read_gpio209
} | tee "$OUT"

echo "Saved to $OUT"
