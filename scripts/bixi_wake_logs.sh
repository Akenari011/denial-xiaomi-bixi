#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_wake_logs.txt
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

: > "$OUT"
for J in $(ls -t "$ROOT"/var/log/journal/*/*.journal* 2>/dev/null | head -n 12); do
  echo "===== $J =====" >> "$OUT"
  strings "$J" | grep -iE 'Power key|pwrkey|wake|DPMS|dpms|lock_frame|lock layout|queued a fresh|powered off KMS|requested compositor-owned|synchronized Flutter|panel-xiaomi|commit_tail|active=|suspend|resume|PM:|deniald|Oops|Call trace|panic|failed|error' | tail -n 350 >> "$OUT"
done

echo "=== outputs.conf ===" >> "$OUT"
cat "$ROOT/home/a/.local/state/denial/outputs.conf" >> "$OUT" 2>/dev/null || true
echo "=== settings power ===" >> "$OUT"
grep -A 12 '"power"' "$ROOT/home/a/.config/denial/settings.json" >> "$OUT" 2>/dev/null || true

umount "$ROOT"
ls -lh "$OUT"
echo "LOGS_OK"
