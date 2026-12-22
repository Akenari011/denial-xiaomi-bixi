#!/system/bin/sh
# Read-only diagnostic for bixi-kernel-63: capture last 3 boots' mdss_probe defer,
# PCIe/DSI status, Smart Transmit crashes, modem-setup refusals, and mcfg_sw loads.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_k63_diag.txt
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
  echo "=== boots (last 8) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager 2>&1 | tail -n 8 || true
  for B in 0 -1 -2; do
    echo "=== boot $B: version + mdss + bixi: + cmd dma ==="
    chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B" -k --no-pager 2>&1 | grep -iE "Linux version|deferring mdss_probe|ready before mdss_probe|still absent after 10s|bixi: waited|cmd dma timeout|power-cycling|resetting DSI|power_on:|disabling automatic modem|Smart Transmit|rtsar" | head -n 45 || true
    echo "=== boot $B: dmail / modem-setup / mcfg_sw ==="
    chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B" --no-pager 2>&1 | grep -iE "the modem crashed|refusing restart|crashed this boot|mcfg_sw|registered, [45]g|data session: refused|1137" | head -n 25 || true
  done
} > "$OUT"
echo "DIAG_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
