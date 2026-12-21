#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

W=/data/local/tmp/bixi41
IMG_SHA=498721405f5d50e0a98a6d8683efb9f1754ea9133081b2794656c3104ef11c48
PATCH_SHA=872dc56cdfcc6a066648e88d90092390814d8b158f7b97dfe2d1293427777817
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-fix-41

rm -rf "$W"; mkdir -p "$W"
curl -fL "$BASE/Image" -o "$W/Image"
curl -fL "$BASE/patch-boot-gki" -o "$W/patch-boot-gki"
chmod 755 "$W/patch-boot-gki"
echo "$IMG_SHA  $W/Image" | sha256sum -c -
echo "$PATCH_SHA  $W/patch-boot-gki" | sha256sum -c -

dd if=/dev/block/by-name/boot_a of="$W/boot_old.img" bs=1048576 count=96 2>/dev/null
[ "$(head -c 8 "$W/boot_old.img")" = "ANDROID!" ] || { echo "BAD_OLD_BOOT"; exit 1; }
dd if="$W/boot_old.img" of="$W/tail.erofs" bs=4096 skip=10467 count=6146 2>/dev/null
TSZ=$(wc -c < "$W/tail.erofs")
[ "$TSZ" = "25174016" ] || { echo "BAD_TAIL_SIZE $TSZ"; exit 1; }
MAGIC=$(od -An -tx1 -j1024 -N4 "$W/tail.erofs" | tr -d ' \n')
[ "$MAGIC" = "e2e1f5e0" ] || { echo "BAD_EROFS_MAGIC $MAGIC"; exit 1; }
echo "TAIL_OK $TSZ $MAGIC"

"$W/patch-boot-gki" "$W/boot_old.img" "$W/Image" "$W/boot_new.img" --tail "$W/tail.erofs"
[ "$(head -c 8 "$W/boot_new.img")" = "ANDROID!" ] || { echo "BAD_ANDROID_MAGIC"; exit 1; }
[ "$(wc -c < "$W/boot_new.img")" = "100663296" ] || { echo "BAD_BOOT_SIZE"; exit 1; }
EXPSHA=$(sha256sum "$W/boot_new.img" | awk '{print $1}')

dd if="$W/boot_new.img" of=/dev/block/by-name/boot_a bs=1048576
sync
GOTSHA=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}')
[ "$GOTSHA" = "$EXPSHA" ] || { echo "READBACK_MISMATCH $GOTSHA != $EXPSHA"; exit 1; }

rm -rf "$W"
echo "FLASH_OK $GOTSHA"
