#!/system/bin/sh
# Read-only diagnostic: capture latest boots + pstore + Smart Transmit / remoteproc / dsi
# from denial rootfs to /sdcard/Download/bixi_panic_diag2.txt. Never modifies anything.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_panic_diag2.txt
cleanup() {
  umount "$ROOT/sys" 2>/dev/null || true
  umount "$ROOT/proc" 2>/dev/null || true
  umount "$ROOT/dev" 2>/dev/null || true
  umount "$ROOT" 2>/dev/null || true
}
trap cleanup EXIT
cleanup

mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true

{
  echo "=== boots (last 10) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager 2>&1 | tail -n 10 || true
  echo "=== boot 0 kernel version + bixi: lines ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 -k --no-pager 2>&1 | grep -iE "Linux version|bixi:|cmd dma|resetting DSI|Turning OFF PHY|PLL turned on|recovery|Smart Transmit|rtsar|remoteproc0|ipa 3f40000|fatal|panic|oops|bug:|call trace" | head -n 100 || true
  echo "=== boot 0 tail (last 80 lines) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | tail -n 80 || true
  echo "=== pstore files ==="
  ls -la "$ROOT/var/lib/systemd/pstore/" 2>&1 || true
  for f in "$ROOT"/var/lib/systemd/pstore/dmesg-* "$ROOT"/var/lib/systemd/pstore/console-ramoops-*; do
    [ -f "$f" ] || continue
    echo "--- $f (tail 60) ---"
    tail -n 60 "$f" 2>&1 || true
  done
} > "$OUT"
echo "DIAG_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
