#!/system/bin/sh
# Tap-friendly read-only collector for /sys/fs/pstore (ramoops) and last_kmsg
# after testing Slot A linux-perpetua boot.
set -u

OUT_DIR="/sdcard/Download/bixi-stage0"
OUT="$OUT_DIR/pstore_dump.txt"
PSTORE_COPY="$OUT_DIR/pstore-files"
mkdir -p "$OUT_DIR" "$PSTORE_COPY"

{
  echo "=== bixi pstore / ramoops dump ==="
  date -u 2>/dev/null || date
  echo "slot_suffix=$(getprop ro.boot.slot_suffix 2>/dev/null)"
  echo "boot_reason=$(getprop ro.boot.bootreason 2>/dev/null)"
  echo ""
  echo "=== /sys/fs/pstore listing ==="
  ls -la /sys/fs/pstore 2>&1 || true
  if [ -d /sys/fs/pstore ]; then
    for f in /sys/fs/pstore/*; do
      [ -e "$f" ] || continue
      base="$(basename "$f")"
      cp "$f" "$PSTORE_COPY/$base" 2>/dev/null || true
      echo ""
      echo "=== FILE: $f ($(wc -c < "$f" 2>/dev/null || echo ?) bytes) ==="
      cat "$f" 2>&1 || true
    done
  fi
  for k in /proc/last_kmsg /sys/fs/pstore/console-ramoops-0 /sys/fs/pstore/console-ramoops; do
    if [ -f "$k" ]; then
      echo ""
      echo "=== EXTRA: $k ==="
      ls -lh "$k" 2>&1 || true
    fi
  done
  echo ""
  echo "=== DONE ==="
} > "$OUT"

chmod 644 "$OUT" 2>/dev/null || true
echo "Saved: $OUT ($(wc -c < "$OUT") bytes)"
ls -la /sys/fs/pstore 2>&1 || true