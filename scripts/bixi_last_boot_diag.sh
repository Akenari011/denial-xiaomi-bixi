#!/system/bin/sh
# Capture latest boot wake/DPMS/panel/DSI + tqftpserv/modem/Smart Transmit diagnostics.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_last_boot_diag.txt
cleanup() {
  umount "$ROOT/sys" 2>/dev/null || true
  umount "$ROOT/proc" 2>/dev/null || true
  umount "$ROOT/dev" 2>/dev/null || true
  umount "$ROOT" 2>/dev/null || true
}
trap cleanup EXIT
cleanup
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true

{
  echo "=== boots ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager 2>&1 | tail -n 8 || true
  echo "=== boot 0: panel / dsi / phy / dpms / lid / modem / tqftpserv ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | grep -iE "panel-xiaomi|dsi[01]|phy[01]|cmd dma|kickoff|dpms|deniald::|Smart Transmit|remoteproc0|tqftp|rmtfs|dmail|power_supply|healthd:|sleep\.target|suspend\.target|bixi: waited" | tail -n 220 || true
  echo "=== /var/lib/tqftpserv ==="
  ls -la "$ROOT/var/lib/tqftpserv" 2>&1 || true
  find "$ROOT/var/lib/tqftpserv" -maxdepth 4 2>/dev/null | head -n 60 || true
  echo "=== /var/lib/systemd/pstore ==="
  ls -lt "$ROOT/var/lib/systemd/pstore" 2>&1 || true
} > "$OUT" 2>&1

cleanup
ls -lh "$OUT"
echo "LAST_BOOT_DIAG_OK"
