#!/system/bin/sh
# 1. Capture latest boots + pstore from denial rootfs to /sdcard/Download/bixi_kernel61_diag.txt
# 2. Restore boot_a from latest bixi_boot_a_before_kernel61_*.img backup (with SHA256 verify).
# Never touches Slot B.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_kernel61_diag.txt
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
  echo "=== pstore files ==="
  ls -la "$ROOT/var/lib/systemd/pstore/" 2>&1 || true
  for f in "$ROOT"/var/lib/systemd/pstore/dmesg-* "$ROOT"/var/lib/systemd/pstore/console-ramoops-*; do
    [ -f "$f" ] || continue
    echo "--- $f (tail 120) ---"
    tail -n 120 "$f" 2>&1 || true
  done
  echo "=== boot 0 (head 40 + key hits) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 -k --no-pager 2>&1 | head -n 40 || true
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 -k --no-pager 2>&1 | grep -iE "bixi:|cmd dma|panic|oops|bug:|call trace|resetting DSI|Turning OFF PHY|PLL turned on|recovery_disabled|battmgr|ldo9|vreg_l9b" | head -n 80 || true
} > "$OUT"
echo "DIAG_SAVED=$OUT ($(wc -c < "$OUT") bytes)"
cleanup

BK=$(ls -1t /sdcard/Download/bixi_boot_a_before_kernel61_*.img 2>/dev/null | head -n 1 || true)
[ -n "$BK" ] && [ -s "$BK" ] || { echo "NO_BACKUP_FOUND"; exit 1; }
[ "$(wc -c < "$BK")" = "100663296" ] || { echo "BAD_BACKUP_SIZE $BK"; exit 1; }
EXPECT_SHA=$(sha256sum "$BK" | awk '{print $1}')
echo "RESTORING=$BK sha=$EXPECT_SHA"
dd if="$BK" of=/dev/block/by-name/boot_a bs=1048576
sync
GOT=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}')
[ "$GOT" = "$EXPECT_SHA" ] || { echo "RESTORE_MISMATCH $GOT != $EXPECT_SHA"; exit 1; }
echo "ROLLBACK_OK $GOT"
