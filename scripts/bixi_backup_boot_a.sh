#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }
TS=$(date +%Y%m%d_%H%M%S)
OUT=/sdcard/Download/bixi_boot_a_${TS}.img
dd if=/dev/block/by-name/boot_a of="$OUT" bs=1048576 count=96
sync
ls -lh "$OUT"
sha256sum "$OUT"
echo "BOOT_A_BACKUP=$OUT"
