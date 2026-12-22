#!/system/bin/sh
# Read-only: dump boot -1 (flicker + QMI 1137) and boot 0 (failed reboot) key lines.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_flicker_bootm1.txt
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
B0=14ef0c3981da49a29bb32146f49b0f63
B1=4362268dc9b34fa3a5c6e1bf7db25d52
{
  echo "=== boot 0 (failed reboot): bixi/pci/dsi/phy ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B0" -k --no-pager 2>&1 | grep -iE "bixi:|pci 0000:01|ath12k|cmd dma|resetting DSI|Turning OFF PHY|PLL turned on|power-cycling|power_on:|prepare |enable seq" | head -n 60 || true
  echo "=== boot -1 (flicker + modem): bixi/panel/bl/dsi ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B1" -k --no-pager 2>&1 | grep -iE "bixi:|panel-xiaomi|bl update|bl delayed|cmd dma|resetting DSI|Smart Transmit|remoteproc0|power-cycling" | head -n 100 || true
  echo "=== boot -1: dmail / modem-setup / brightness ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B1" --no-pager 2>&1 | grep -iE "dmail|modem-setup|1137|0x000e|brightness|backlight" | head -n 80 || true
} > "$OUT"
echo "DIAG_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
