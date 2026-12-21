#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi-tailbuild
TREE_SHA=b73a7591784dcf6d6670132b134bcbb4583e7cb189b89e763e9f085ba0ebbfc0
IMG_SHA=c3562892b7172a1b6e443e9fa76cf7da85a1f8232bca585749e537589960fc02
PATCH_SHA=872dc56cdfcc6a066648e88d90092390814d8b158f7b97dfe2d1293427777817
MKFS_SHA=10a99d9a9938a51acceb894ab458d67f13593b9c1cd8f4c7e8cda4acf640ad8c
TREE_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-tail-base
FIX46_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-fix-46

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W/tree"

curl -fL "$TREE_BASE/bixi-tail-old-tree.tar.gz" -o "$W/tree.tar.gz"
echo "$TREE_SHA  $W/tree.tar.gz" | sha256sum -c -
tar -xzf "$W/tree.tar.gz" -C "$W/tree"
T="$W/tree/7.3.7-devices18-bixi"
[ -d "$T/kernel" ] || { echo "BAD_TAIL_TREE"; exit 1; }

FW="$ROOT/usr/lib/firmware"
D="$T/firmware"
mkdir -p "$D/ath12k/WCN7860/hw2.0" "$D/qca" "$D/qcom/sm8750/xiaomi/bixi"
cp -a "$FW/ath12k/WCN7860/hw2.0/." "$D/ath12k/WCN7860/hw2.0/"
cp -a "$FW/qcom/gen80000_sqe.fw" "$FW/qcom/gen80000_gmu.bin" "$FW/qcom/gen80000_aqe.fw" "$D/qcom/"
cp -a "$FW/qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn" "$FW/qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn" "$D/qcom/sm8750/xiaomi/bixi/"
cp -a "$FW/qca/gngbtfw20.mbn" "$FW/qca/gngbtnv20.bin" "$D/qca/"
cp -a "$FW/regulatory.db" "$FW/regulatory.db.p7s" "$D/"
echo 'tail firmware files:'
find "$D/ath12k" "$D/qca" "$D/qcom" -type f | wc -l

echo 'building LZMA erofs tail...'
curl -fL "$TREE_BASE/mkfs.erofs.aarch64" -o "$W/mkfs.erofs"
echo "$MKFS_SHA  $W/mkfs.erofs" | sha256sum -c -
chmod 755 "$W/mkfs.erofs"
TB="$ROOT/tmp/bixi-tailbuild"
rm -rf "$TB"; mkdir -p "$TB"
cp -a "$W/tree" "$TB/tree"
cp "$W/mkfs.erofs" "$TB/mkfs.erofs"
chmod 755 "$TB/mkfs.erofs"
chroot "$ROOT" /bin/sh -c 'export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin; /tmp/bixi-tailbuild/mkfs.erofs -zlzma /tmp/bixi-tailbuild/tail.erofs /tmp/bixi-tailbuild/tree'
cp "$TB/tail.erofs" "$W/tail.erofs"
rm -rf "$TB"
TSZ=$(wc -c < "$W/tail.erofs")
echo "tail size=$TSZ"
[ "$TSZ" -gt 1000000 ] && [ "$TSZ" -lt 50000000 ] || { echo "BAD_TAIL_SIZE $TSZ"; exit 1; }

curl -fL "$FIX46_BASE/Image" -o "$W/Image"
curl -fL "$FIX46_BASE/patch-boot-gki" -o "$W/patch-boot-gki"
echo "$IMG_SHA  $W/Image" | sha256sum -c -
echo "$PATCH_SHA  $W/patch-boot-gki" | sha256sum -c -
chmod 755 "$W/patch-boot-gki"

dd if=/dev/block/by-name/boot_a of="$W/boot_old.img" bs=1048576 count=96 2>/dev/null
"$W/patch-boot-gki" "$W/boot_old.img" "$W/Image" "$W/boot_new.img" --tail "$W/tail.erofs"
[ "$(head -c 8 "$W/boot_new.img")" = "ANDROID!" ] || { echo "BAD_BOOT_MAGIC"; exit 1; }
[ "$(wc -c < "$W/boot_new.img")" = "100663296" ] || { echo "BAD_BOOT_SIZE"; exit 1; }
NEW_SHA=$(sha256sum "$W/boot_new.img" | awk '{print $1}')
echo "new boot sha=$NEW_SHA"

dd if="$W/boot_new.img" of=/dev/block/by-name/boot_a bs=1048576
sync
GOT=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}')
[ "$GOT" = "$NEW_SHA" ] || { echo "READBACK_MISMATCH $GOT != $NEW_SHA"; exit 1; }
echo "FLASH_OK $GOT"
