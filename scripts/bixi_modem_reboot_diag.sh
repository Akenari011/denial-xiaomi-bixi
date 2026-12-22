#!/system/bin/sh
# Capture exact dmail/modem-setup/remoteproc0/Smart Transmit/reboot-hang logs.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_modem_reboot_diag.txt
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
  for B in 0 -1; do
    echo "=== boot $B: dmail / modem / remoteproc0 / ipa / rmtfs / tqftp ==="
    chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B" --no-pager 2>&1 | grep -iE "dmail|modem-setup|remoteproc0|modem|Smart Transmit|rtsar|rmtfs|ipa |voice preference|failed:" | tail -n 120 || true
  done
  echo "=== boot 0 last 40 lines ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | tail -n 40 || true
} > "$OUT" 2>&1

cleanup
ls -lh "$OUT"
echo "MODEM_REBOOT_DIAG_OK"
