#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

W=/data/local/tmp/bixi-restore46
BOOT_SHA=67534657cbdfece97837fa8314eef975e28291303ced9f4d3a596a097a4641a6
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-restore-46-full

rm -rf "$W"; mkdir -p "$W"
curl -fL "$BASE/boot.img" -o "$W/boot.img"
echo "$BOOT_SHA  $W/boot.img" | sha256sum -c -
[ "$(wc -c < "$W/boot.img")" = "100663296" ] || { echo "BAD_BOOT_SIZE"; exit 1; }
[ "$(head -c 8 "$W/boot.img")" = "ANDROID!" ] || { echo "BAD_ANDROID_MAGIC"; exit 1; }

dd if="$W/boot.img" of=/dev/block/by-name/boot_a bs=1048576
sync
GOT=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}')
[ "$GOT" = "$BOOT_SHA" ] || { echo "READBACK_MISMATCH $GOT"; exit 1; }

rm -rf "$W"
echo "FLASH_OK $GOT"
