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
for F in /usr/bin/steinerd /usr/bin/steinerctl /usr/bin/hexagonrpcd /usr/bin/adsprpcd /usr/lib/systemd/system/steinerd.service /usr/lib/systemd/system/hexagonrpcd@.service /usr/lib/systemd/system/hexagonrpcd@adsp.service /usr/lib/systemd/system/adsprpcd.service /etc/steinerd /etc/phonewave /usr/share/steinerd; do
  if [ -e "$ROOT$F" ]; then ls -ld "$ROOT$F" >> "$OUT" 2>&1; else echo "MISSING $F" >> "$OUT"; fi
done
echo "=== systemd units matching ===" >> "$OUT"
ls "$ROOT/usr/lib/systemd/system" 2>/dev/null | grep -iE 'steiner|hexagon|adspr|sensor|lid|phonewave|denial' >> "$OUT" || true
ls "$ROOT/etc/systemd/system" 2>/dev/null | grep -iE 'steiner|hexagon|adspr|sensor|lid|phonewave|denial' >> "$OUT" || true
ls "$ROOT/usr/lib/systemd/system/multi-user.target.wants" 2>/dev/null | grep -iE 'steiner|hexagon|adspr|sensor|lid|phonewave' >> "$OUT" || true

echo "=== journal grep ===" >> "$OUT"
for J in $(ls -t "$ROOT"/var/log/journal/*/*.journal* 2>/dev/null | head -n 8); do
  echo "----- $J -----" >> "$OUT"
  strings "$J" | grep -iE 'steiner|hexagon|adsprpc|libssc|sensor|hinge|flip|LidClosed|SW_LID|lid_switch|output_policy|covered|DSI-2|DSI-1|deniald|the lid' | tail -n 500 >> "$OUT" || true
done

echo "=== outputs.conf ===" >> "$OUT"
cat "$ROOT/home/a/.local/state/denial/outputs.conf" >> "$OUT" 2>/dev/null || true
echo "=== settings display ===" >> "$OUT"
grep -n -A 30 '"display"' "$ROOT/home/a/.config/denial/settings.json" >> "$OUT" 2>/dev/null || true
echo "=== denial version ===" >> "$OUT"
cat "$ROOT/usr/share/denial/version" >> "$OUT" 2>/dev/null || true

umount "$ROOT"
ls -lh "$OUT"
echo "LID_DIAG_OK"
