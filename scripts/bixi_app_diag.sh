#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_app_diag.txt
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
: > "$OUT"
echo '=== /usr/lib/denial-apps ===' >> "$OUT"
ls -l "$ROOT/usr/lib/denial-apps" >> "$OUT" 2>&1
echo '=== desktop entries ===' >> "$OUT"
for f in "$ROOT"/usr/share/applications/*.desktop "$ROOT"/usr/local/share/applications/*.desktop; do
  [ -f "$f" ] || continue
  echo "--- ${f#$ROOT} ---" >> "$OUT"
  grep -H -E '^(Name|Exec|TryExec|Type|X-Denial|X-Droidloom)' "$f" >> "$OUT" 2>&1
done
echo '=== denial app dirs ===' >> "$OUT"
find "$ROOT/usr/lib/denial-apps" -maxdepth 2 -printf '%M %u:%g %p\n' 2>/dev/null | head -n 100 >> "$OUT"
echo '=== outputs.conf ===' >> "$OUT"
cat "$ROOT/home/a/.local/state/denial/outputs.conf" >> "$OUT" 2>&1
umount "$ROOT"
echo "APP_DIAG $OUT"
