#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

BK=${1:-$(ls -t /sdcard/Download/bixi_boot_a*.img 2>/dev/null | head -n 1)}
[ -n "$BK" ] || { echo "NO_BACKUP_FOUND"; exit 1; }
[ "$(wc -c < "$BK")" = "100663296" ] || { echo "BAD_BACKUP_SIZE $BK"; exit 1; }
echo "restoring $BK"
SHA=$(sha256sum "$BK" | awk '{print $1}')
echo "backup sha=$SHA"
dd if="$BK" of=/dev/block/by-name/boot_a bs=1048576
sync
GOT=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}')
[ "$GOT" = "$SHA" ] || { echo "READBACK_MISMATCH $GOT != $SHA"; exit 1; }
echo "RESTORE_OK $GOT"
