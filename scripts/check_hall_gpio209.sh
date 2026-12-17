#!/system/bin/sh
# Pure read-only Hall / Lid GPIO & sensor polarity survey for Xiaomi MIX Flip 2 (bixi).
# Safe to run on stock Android with SukiSU root (no writes, no flashing, no slot changes).

set -u
OUT="${1:-/sdcard/Download/bixi-stage0/hall_gpio209_check.txt}"
TMP="/sdcard/Download/bixi-stage0/.hall_tmp"
mkdir -p "$(dirname "$OUT")" "$TMP"

DBG_DIR="$(awk '$3 == "debugfs" { print $2; exit }' /proc/mounts 2>/dev/null || true)"
if [ -z "$DBG_DIR" ] && [ -d /sys/kernel/debug ]; then
  DBG_DIR="/sys/kernel/debug"
fi

snapshot() {
  tag="$1"
  f="$TMP/$tag.txt"
  : > "$f"
  if [ -n "$DBG_DIR" ] && [ -r "$DBG_DIR/gpio" ]; then
    sed 's/^/[gpio] /' "$DBG_DIR/gpio" >> "$f" 2>/dev/null || true
  fi
  if [ -n "$DBG_DIR" ] && [ -d "$DBG_DIR/pinctrl" ]; then
    for pf in "$DBG_DIR"/pinctrl/*/pins "$DBG_DIR"/pinctrl/*; do
      if [ -f "$pf" ] && [ -r "$pf" ]; then
        b="$(basename "$(dirname "$pf")")/$(basename "$pf")"
        sed "s|^|[$b] |" "$pf" >> "$f" 2>/dev/null || true
      fi
    done
  fi
  # Also inspect any sysfs hall/hinge/lid/flip nodes if exposed
  for sp in /sys/class/switch/*/state /sys/class/extcon/*/state /sys/devices/platform/soc/*.qcom,smp2p*/* /sys/bus/i2c/devices/*/*hall*; do
    if [ -r "$sp" ] && [ -f "$sp" ]; then
      val="$(head -c 128 "$sp" 2>/dev/null | tr '\n' ' ')"
      echo "[sys:$sp] $val" >> "$f"
    fi
  done
  # Check hinge / hall sensor last reading from Android sensorservice if available
  if command -v dumpsys >/dev/null 2>&1; then
    dumpsys sensorservice 2>/dev/null | grep -iE -A2 "hinge|hall|lid|flip|fold" | head -n 40 | sed 's/^/[sensor] /' >> "$f" || true
  fi
}

{
  echo "=== Xiaomi MIX Flip 2 Hall / Lid Polarity Survey ==="
  date
  echo "DBG_DIR=$DBG_DIR"
  if [ -n "$DBG_DIR" ]; then
    echo "DBG entries (gpio/pinctrl): $(ls "$DBG_DIR" 2>/dev/null | grep -E 'gpio|pinctrl' | tr '\n' ' ')"
  fi

  echo "--- Collecting Step 1: Lid OPEN baseline ---" >&2
  snapshot "s1_open"

  echo ">>> Please CLOSE the lid now and keep it closed for 6 seconds..." >&2
  sleep 6
  snapshot "s2_closed"

  echo ">>> Please OPEN the lid now (waiting 6 seconds)..." >&2
  sleep 6
  snapshot "s3_reopen"

  echo "=== Explicit GPIO 209 lines across 3 snapshots ==="
  for tag in s1_open s2_closed s3_reopen; do
    echo "[$tag]"
    grep -E "209|hall" "$TMP/$tag.txt" | head -n 30 || echo "  (none)"
  done

  echo "=== Changed lines between OPEN (s1) and CLOSED (s2) ==="
  # Show lines present in s1 or s2 that differ (ignoring timestamps/unrelated busy counters where possible)
  awk '
    NR==FNR { a[$0]=1; next }
    !($0 in a) { print "+CLOSED: " $0 }
  ' "$TMP/s1_open.txt" "$TMP/s2_closed.txt" | head -n 120
  echo "=== Lines in OPEN (s1) absent in CLOSED (s2) ==="
  awk '
    NR==FNR { a[$0]=1; next }
    !($0 in a) { print "-OPEN:   " $0 }
  ' "$TMP/s2_closed.txt" "$TMP/s1_open.txt" | head -n 120

  echo "=== Changed lines restored on RE-OPEN (s3 vs s2) ==="
  awk '
    NR==FNR { a[$0]=1; next }
    !($0 in a) { print "+REOPEN: " $0 }
  ' "$TMP/s2_closed.txt" "$TMP/s3_reopen.txt" | head -n 120
} | tee "$OUT"

rm -rf "$TMP"
echo "Saved to $OUT"
