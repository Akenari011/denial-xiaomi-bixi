#!/system/bin/sh
# Read-only: dump boot -1 (14:55:20 -> 14:58:49 sudden reboot) tail and key events.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_bootm1_diag.txt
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
BID=ae5f8ad1809c43b982569f4bd147d269
{
  echo "=== boot -1 ($BID) key events ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$BID" --no-pager 2>&1 | grep -iE "bixi:|Smart Transmit|rtsar|remoteproc0|ipa 3f40000|dmail|crash|fatal|panic|oops|recovery|reboot|shutdown|reset|watchdog|poweroff|healthd" | tail -n 100 || true
  echo "=== boot -1 ($BID) tail (last 80 lines) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$BID" --no-pager 2>&1 | tail -n 80 || true
} > "$OUT"
echo "DIAG_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
