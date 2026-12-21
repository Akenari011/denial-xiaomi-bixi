#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_kernel_diag.txt

trap 'umount "$ROOT/sys" 2>/dev/null || true; umount "$ROOT/proc" 2>/dev/null || true; umount "$ROOT/dev" 2>/dev/null || true; umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true

: > "$OUT"
echo "=== boots (tail) ===" >> "$OUT"
if [ -x "$ROOT/usr/bin/journalctl" ]; then
  timeout 15 chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager 2>&1 | tail -n 30 >> "$OUT" || true
  echo "=== full kernel journal (last 9000 lines) ===" >> "$OUT"
  timeout 120 chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -k -o short-precise --no-pager 2>&1 | tail -n 9000 >> "$OUT" || true
else
  echo "NO_JOURNALCTL" >> "$OUT"
fi

echo "=== pstore files ===" >> "$OUT"
for F in $(ls -t "$ROOT"/var/lib/systemd/pstore/* 2>/dev/null | head -n 5); do
  echo "--- $F ---" >> "$OUT"
  ls -l "$F" >> "$OUT" 2>&1 || true
  strings "$F" 2>/dev/null | tail -n 1500 >> "$OUT" || true
done

umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT"
ls -lh "$OUT"
echo "KERNEL_DIAG_OK"
