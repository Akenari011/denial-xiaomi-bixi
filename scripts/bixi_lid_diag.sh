#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_lid_diag.txt

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

: > "$OUT"
echo "=== binaries/services ===" >> "$OUT"
for F in /usr/bin/steinerd /usr/bin/steinerd.bak-pre-lid /usr/bin/steinerctl /usr/bin/hexagonrpcd /usr/lib/systemd/system/steinerd.service /etc/modules-load.d/uinput.conf /usr/lib/elogind/system-sleep/denial-suspend-mode /usr/lib/systemd/system-sleep/denial-suspend-mode; do
  if [ -e "$ROOT$F" ]; then ls -ld "$ROOT$F" >> "$OUT" 2>&1; else echo "MISSING $F" >> "$OUT"; fi
done
echo "=== steinerd hash ===" >> "$OUT"
sha256sum "$ROOT/usr/bin/steinerd" >> "$OUT" 2>&1 || true
echo "=== uinput module ===" >> "$OUT"
ls "$ROOT"/usr/lib/modules/*/kernel/drivers/input/misc/uinput.ko* >> "$OUT" 2>&1 || echo "NO_UINPUT_MODULE" >> "$OUT"

echo "=== outputs.conf ===" >> "$OUT"
cat "$ROOT/home/a/.local/state/denial/outputs.conf" >> "$OUT" 2>/dev/null || true
echo "=== settings display ===" >> "$OUT"
grep -n -A 30 '"display"' "$ROOT/home/a/.config/denial/settings.json" >> "$OUT" 2>/dev/null || true

echo "=== journal grep ===" >> "$OUT"
for J in $(ls -t "$ROOT"/var/log/journal/*/*.journal* 2>/dev/null | head -n 8); do
  echo "----- $J -----" >> "$OUT"
  strings "$J" | grep -iE 'steiner|hexagon|adsprpc|libssc|hinge|lid|flip|SW_LID|uinput|panel-xiaomi|msm_dsi|dsi_|dpu_|drm|deniald|DSI-1|DSI-2|LidClosed|wake|DPMS|lock_frame|flutter|suspend|resume|watchdog|panic|Oops|BUG' | tail -n 1000 >> "$OUT" || true
done

umount "$ROOT"
ls -lh "$OUT"
echo "LID_DIAG_OK"
