#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_display_logs.txt
PAT='Linux version|Kernel command line|panel-xiaomi|panel_bridge|msm_dsi|dsi_|dsi |ae94000|ae96000|ae95000|ae97000|PLL|link clock|power on host|enable host|pre_enable|post_disable|commit_tail|modeset|dpu_|drm:|mdss|display|ramoops|pstore|panic|Oops|Call trace|BUG:|watchdog|deniald|DPMS|dpms|wake key|Power key|pwrkey|Flutter|KMS output|powered off|queued a fresh|locked the session|synchronized Flutter|requested compositor|suspend|resume|timeout|timed out'

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

: > "$OUT"
echo "=== current slot: $(getprop ro.boot.slot_suffix 2>/dev/null || true) ===" >> "$OUT"
echo "=== journal files ===" >> "$OUT"
ls -lt "$ROOT"/var/log/journal/*/*.journal* 2>/dev/null | head -n 40 >> "$OUT" || true

for J in $(ls -t "$ROOT"/var/log/journal/*/*.journal* 2>/dev/null | head -n 24); do
  echo "===== $J =====" >> "$OUT"
  strings "$J" | grep -iE "$PAT" | tail -n 600 >> "$OUT"
done

echo "=== pstore files ===" >> "$OUT"
for P in $(ls -t "$ROOT"/var/lib/systemd/pstore/* 2>/dev/null | head -n 6); do
  echo "----- $P -----" >> "$OUT"
  strings "$P" | grep -iE 'panel|dsi|dpu|drm|mdss|timeout|timed out|error|failed|panic|Oops|BUG|watchdog|reset' | tail -n 300 >> "$OUT" || true
done

echo "=== outputs.conf ===" >> "$OUT"
cat "$ROOT/home/a/.local/state/denial/outputs.conf" >> "$OUT" 2>/dev/null || true
echo "=== settings power ===" >> "$OUT"
grep -A 12 '"power"' "$ROOT/home/a/.config/denial/settings.json" >> "$OUT" 2>/dev/null || true

umount "$ROOT"
ls -lh "$OUT"
echo "LOGS_OK"
