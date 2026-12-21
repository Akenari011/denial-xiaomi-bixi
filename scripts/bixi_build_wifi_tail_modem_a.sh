#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
MA=/data/local/tmp/ma
W=/data/local/tmp/bixi-tailbuild-modema
TREE_SHA=b73a7591784dcf6d6670132b134bcbb4583e7cb189b89e763e9f085ba0ebbfc0
IMG_SHA=c3562892b7172a1b6e443e9fa76cf7da85a1f8232bca585749e537589960fc02
PATCH_SHA=872dc56cdfcc6a066648e88d90092390814d8b158f7b97dfe2d1293427777817
TREE_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-tail-base
FIX46_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-fix-46

cleanup() { umount "$ROOT" 2>/dev/null || true; umount "$MA" 2>/dev/null || true; }
trap cleanup EXIT
cleanup
mkdir -p "$ROOT" "$MA"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }
mount -t vfat -o ro /dev/block/by-name/modem_a "$MA" || { echo "MOUNT_MODEM_A_FAILED"; exit 1; }
[ -f "$MA/image/peach/amss.bin" ] || { echo "MODEM_A_PEACH_MISSING"; exit 1; }
echo 'modem_a amss.bin:'; sha256sum "$MA/image/peach/amss.bin"

rm -rf "$W"; mkdir -p "$W/tree"
curl -fL "$TREE_BASE/bixi-tail-old-tree.tar.gz" -o "$W/tree.tar.gz"
echo "$TREE_SHA  $W/tree.tar.gz" | sha256sum -c -
tar -xzf "$W/tree.tar.gz" -C "$W/tree"
T="$W/tree/7.3.7-devices18-bixi"
[ -d "$T/kernel" ] || { echo "BAD_TAIL_TREE"; exit 1; }

D="$T/firmware"
mkdir -p "$D/ath12k/WCN7860/hw2.0" "$D/qca" "$D/qcom/sm8750/xiaomi/bixi"
cp -a "$MA/image/peach/." "$D/ath12k/WCN7860/hw2.0/"
cp -a "$ROOT/usr/lib/firmware/qcom/gen80000_sqe.fw" "$ROOT/usr/lib/firmware/qcom/gen80000_gmu.bin" "$ROOT/usr/lib/firmware/qcom/gen80000_aqe.fw" "$D/qcom/"
cp -a "$ROOT/usr/lib/firmware/qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn" "$ROOT/usr/lib/firmware/qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn" "$D/qcom/sm8750/xiaomi/bixi/"
cp -a "$ROOT/usr/lib/firmware/qca/gngbtfw20.mbn" "$ROOT/usr/lib/firmware/qca/gngbtnv20.bin" "$D/qca/"
cp -a "$ROOT/usr/lib/firmware/regulatory.db" "$ROOT/usr/lib/firmware/regulatory.db.p7s" "$D/"
echo 'copied amss.bin hash:'; sha256sum "$D/ath12k/WCN7860/hw2.0/amss.bin"
echo 'tail firmware files:'; find "$D/ath12k" "$D/qca" "$D/qcom" -type f | wc -l

echo 'building phonewave-style LZ4HC erofs tail...'
/system/bin/mkfs.erofs --quiet -b4096 -zlz4hc --all-root -T0 "$W/tail.erofs" "$W/tree"
TSZ=$(wc -c < "$W/tail.erofs")
echo "tail size=$TSZ"
[ "$TSZ" -gt 1000000 ] && [ "$TSZ" -lt 50000000 ] || { echo "BAD_TAIL_SIZE $TSZ"; exit 1; }

curl -fL "$FIX46_BASE/Image" -o "$W/Image"
curl -fL "$FIX46_BASE/patch-boot-gki" -o "$W/patch-boot-gki"
echo "$IMG_SHA  $W/Image" | sha256sum -c -
echo "$PATCH_SHA  $W/patch-boot-gki" | sha256sum -c -
chmod 755 "$W/patch-boot-gki"

TS=$(date +%Y%m%d_%H%M%S)
BK=/sdcard/Download/bixi_boot_a_before_modem_a_${TS}.img
dd if=/dev/block/by-name/boot_a of="$BK" bs=1048576 count=96 2>/dev/null
sync
[ "$(wc -c < "$BK")" = "100663296" ] || { echo "BACKUP_FAILED"; exit 1; }
echo "backup=$BK"
sha256sum "$BK"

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
