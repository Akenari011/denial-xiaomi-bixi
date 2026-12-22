#!/system/bin/sh
# Read-only: dump boot -1 (14:55:20 -> 14:58:49 sudden reboot) tail and key events.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_bootm1_diag.txt
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }
{
  echo "=== boot -1 key events ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b -1 --no-pager 2>&1 | grep -iE "bixi:|Smart Transmit|rtsar|remoteproc0|ipa 3f40000|dmail|crash|fatal|panic|oops|recovery|reboot|shutdown|reset|watchdog|poweroff|healthd" | tail -n 100 || true
  echo "=== boot -1 tail (last 60 lines) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b -1 --no-pager 2>&1 | tail -n 60 || true
  echo "=== boot -2 Smart Transmit / crash tail ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b -2 --no-pager 2>&1 | grep -iE "Smart Transmit|rtsar|remoteproc0|ipa 3f40000|dmail|crash|fatal" | tail -n 40 || true
} > "$OUT"
echo "DIAG_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
