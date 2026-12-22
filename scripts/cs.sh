#!/system/bin/sh
# Read-only: dump bixi-ssgtzd.service, bixi-pfm-loader.service, and modem crash
# lines from the latest Denial boot (boot 0) to /sdcard/Download/bixi_ssg_log.txt.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: slot=$SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_ssg_log.txt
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
  echo "=== boot 0: bixi-ssgtzd ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 -u bixi-ssgtzd --no-pager 2>&1 | tail -n 80 || true
  echo "=== boot 0: modem crash / Smart Transmit ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 -k --no-pager 2>&1 | grep -iE "Smart Transmit|rtsar|fatal error|qcom_q6v5|remoteproc.*modem" | tail -n 25 || true
  echo "=== boot 0: dmail / modem-setup ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | grep -iE "dmail:.*(registered|crashed|refused|mcfg)|modem-setup:" | tail -n 25 || true
} > "$OUT"
echo "SAVED=$OUT ($(wc -c < "$OUT") bytes)"
