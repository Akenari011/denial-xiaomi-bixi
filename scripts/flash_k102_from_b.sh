#!/system/bin/sh
# Flash K102 boot_a (preserving Phonewave tail.erofs) from Slot B HyperOS.
# Never touches Slot B or any partition other than boot_a.
set -eu

SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: slot is '$SLOT', expected _b"; exit 1; }

D=/sdcard/Download/k102-boot2
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-k102-boot-2
PBG_SHA=028e22da7d7d3376949554cdab8e05e7183032cd457209a1a26761e8880c4297
IMG_SHA=35e672034f43710eba02ae0c5f238ad894858cb470bd9afe88c7a80ea61227ce

mkdir -p "$D"
[ -f "$D/patch-boot-gki" ] || curl -fSL --connect-timeout 15 "$BASE/patch-boot-gki" -o "$D/patch-boot-gki"
[ -f "$D/Image" ] || curl -fSL --connect-timeout 15 "$BASE/Image" -o "$D/Image"
printf '%s  %s\n%s  %s\n' "$PBG_SHA" "$D/patch-boot-gki" "$IMG_SHA" "$D/Image" | sha256sum -c -

W=/data/local/tmp/k102-flash
M=$W/denial_mnt
rm -rf "$W" && mkdir -p "$W" "$M"
trap 'umount "$M" 2>/dev/null || true; rm -rf "$W"' EXIT

cp "$D/patch-boot-gki" "$W/patch-boot-gki"
chmod 755 "$W/patch-boot-gki"

mount -t ext4 -o ro /dev/block/by-name/denial "$M"
BAK="$M/var/backups/bixi/boot_a.bak-pre-k102.img"
[ -f "$BAK" ] || { echo "ABORT: backup not found at $BAK"; exit 1; }

"$W/patch-boot-gki" "$BAK" "$D/Image" "$W/boot_a.k102.img" --keep-tail

PART_SZ=$(blockdev --getsize64 /dev/block/by-name/boot_a)
IMG_SZ=$(wc -c < "$W/boot_a.k102.img" | tr -d ' ')
[ "$IMG_SZ" = "$PART_SZ" ] || { echo "ABORT: size mismatch ($IMG_SZ != $PART_SZ)"; exit 1; }

dd if="$W/boot_a.k102.img" of=/dev/block/by-name/boot_a bs=1048576 conv=fsync
sync
echo "=== boot_a K102 (with tail.erofs) flashed OK! ==="
