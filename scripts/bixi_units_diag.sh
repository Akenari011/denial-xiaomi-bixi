#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi_units_diag.txt
ROOT=/data/local/tmp/d
: > "$OUT"
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo MOUNT_FAILED; exit 1; }

echo "=== hexagon units in /usr/lib/systemd/system ===" >> "$OUT"
ls -la "$ROOT/usr/lib/systemd/system" 2>&1 | grep -iE 'hexagon|sensor|steiner' >> "$OUT" || true
echo "=== hexagon units in /etc/systemd/system ===" >> "$OUT"
ls -laR "$ROOT/etc/systemd/system" 2>&1 | grep -iE 'hexagon|sensor|steiner|multi-user.*:' >> "$OUT" || true
echo "=== wants dirs ===" >> "$OUT"
for d in usr/lib/systemd/system/multi-user.target.wants usr/lib/systemd/system/graphical.target.wants etc/systemd/system/multi-user.target.wants etc/systemd/system/graphical.target.wants; do
  echo "--- $d ---" >> "$OUT"
  ls -la "$ROOT/$d" 2>&1 >> "$OUT" || true
done
echo "=== unit contents ===" >> "$OUT"
for f in "$ROOT"/usr/lib/systemd/system/hexagonrpcd* "$ROOT"/etc/systemd/system/hexagonrpcd*; do
  [ -e "$f" ] || continue
  echo "--- $f ---" >> "$OUT"
  if [ -L "$f" ]; then readlink "$f" >> "$OUT" 2>&1 || true; fi
  cat "$f" >> "$OUT" 2>&1 || true
done
echo "=== hexagonrpcd files ===" >> "$OUT"
ls -la "$ROOT/usr/lib/hexagonrpcd" >> "$OUT" 2>&1 || true
ls -la "$ROOT/usr/bin/hexagonrpcd" "$ROOT/usr/bin/steinerctl" >> "$OUT" 2>&1 || true
echo "=== tail units in rootfs? ===" >> "$OUT"
find "$ROOT/usr/lib" -maxdepth 3 -iname '*tail*' -o -iname '*phonewave*' 2>/dev/null | head -n 60 >> "$OUT" || true
umount "$ROOT"
ls -lh "$OUT"
echo UNITS_DIAG_OK
