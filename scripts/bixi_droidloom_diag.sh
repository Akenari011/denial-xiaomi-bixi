#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_droidloom_diag.txt
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
: > "$OUT"
echo '=== cell.json ===' >> "$OUT"
ls -l "$ROOT/etc/droidloom" >> "$OUT" 2>&1
cat "$ROOT/etc/droidloom/cell.json" >> "$OUT" 2>&1
echo '=== permissions ===' >> "$OUT"
ls -ld "$ROOT/usr" "$ROOT/usr/lib" "$ROOT/usr/lib/droidloom" "$ROOT/etc/droidloom" >> "$OUT" 2>&1
readlink -f "$ROOT/usr/lib" >> "$OUT" 2>&1
echo '=== droidloom tree ===' >> "$OUT"
find "$ROOT/usr/lib/droidloom" -maxdepth 4 -printf '%M %u:%g %p -> %l\n' 2>/dev/null | head -n 200 >> "$OUT"
echo '=== addon manifest ===' >> "$OUT"
cat "$ROOT/usr/lib/droidloom/addons/gapps/manifest.json" >> "$OUT" 2>&1
echo '=== droidloomctl/helper ===' >> "$OUT"
ls -l "$ROOT/usr/bin/droidloomctl" "$ROOT/usr/lib/droidloom/droidloom-package-helper" >> "$OUT" 2>&1
echo '=== pacman droidloom packages ===' >> "$OUT"
ls -d "$ROOT/var/lib/pacman/local"/droidloom* >> "$OUT" 2>&1
echo '=== service state units ===' >> "$OUT"
ls -l "$ROOT/etc/systemd/system/denial.service.d/user.conf" "$ROOT/home/a/.config/systemd/user/graphical-session.target.wants/droidloom.service" >> "$OUT" 2>&1
umount "$ROOT"
echo "DROIDLOOM_DIAG $OUT"
