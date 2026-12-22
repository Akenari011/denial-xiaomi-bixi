#!/system/bin/sh
# Read-only: capture boot 0 dmail/tqftpserv/mcfg_sw/Smart Transmit lines
# and verify /vendor/firmware_mnt/image/modem_pr/mcfg/configs/mcfg_sw/generic/China/CU.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: slot=$SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_5g_diag.txt
cleanup() {
  umount "$ROOT/sys" 2>/dev/null || true
  umount "$ROOT/proc" 2>/dev/null || true
  umount "$ROOT/dev" 2>/dev/null || true
  umount "$ROOT" 2>/dev/null || true
}
trap cleanup EXIT
cleanup
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT"
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true
{
  echo "=== boot 0: dmail + tqftpserv + mcfg_sw + crash ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | grep -iE "dmail:|tqftpserv|mcfg_sw|Smart Transmit|rtsar|fatal error|voice pref" | head -n 80 || true
  echo "=== dmail binary hash ==="
  sha256sum "$ROOT/usr/bin/dmail" 2>&1 || true
  echo "=== China/CU mcfg_sw check ==="
  ls -la /vendor/firmware_mnt/image/modem_pr/mcfg/configs/mcfg_sw/generic/China/CU/ 2>&1 || true
  grep -iE 'CU|Unicom|460' /vendor/firmware_mnt/image/modem_pr/mcfg/configs/mcfg_sw/oem_sw.txt 2>&1 | head -n 20 || true
} > "$OUT"
echo "SAVED=$OUT ($(wc -c < "$OUT") bytes)"
