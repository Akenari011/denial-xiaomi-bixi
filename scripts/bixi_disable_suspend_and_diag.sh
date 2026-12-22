#!/system/bin/sh
# 1. Capture latest boot journal tail + pstore/ramoops to /sdcard/Download/bixi_panic_diag.txt
# 2. Temporarily mask sleep.target/suspend.target so s2idle stops hanging/rebooting.
#    Undo anytime by removing /etc/systemd/system/{sleep,suspend}.target symlinks.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_panic_diag.txt
cleanup() {
  umount "$ROOT/sys" 2>/dev/null || true
  umount "$ROOT/proc" 2>/dev/null || true
  umount "$ROOT/dev" 2>/dev/null || true
  umount "$ROOT" 2>/dev/null || true
}
trap cleanup EXIT
cleanup

mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true

: > "$OUT"
{
  echo "=== boots (tail) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager 2>&1 | tail -n 10 || true
  echo "=== boot 0 tail ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | tail -n 100 || true
  echo "=== boot -1 tail ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b -1 --no-pager 2>&1 | tail -n 100 || true
  echo "=== pstore files ==="
  ls -lt "$ROOT"/var/lib/systemd/pstore/ 2>&1 || true
  for f in $(ls -t "$ROOT"/var/lib/systemd/pstore/* 2>/dev/null | head -n 3); do
    echo "--- $f ---"
    strings "$f" 2>/dev/null | tail -n 120 || true
  done
} >> "$OUT" 2>&1

ln -sf /dev/null "$ROOT/etc/systemd/system/sleep.target"
ln -sf /dev/null "$ROOT/etc/systemd/system/suspend.target"
echo "MASKED sleep.target & suspend.target"

sync
cleanup
ls -lh "$OUT"
echo "SUSPEND_MASK_AND_DIAG_OK"
