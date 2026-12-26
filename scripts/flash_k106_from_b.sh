#!/system/bin/sh
# Flash K106 full matched kernel (Image + matched 7.3.7-devices18-bixi tail.erofs) from Slot B HyperOS.
# Includes: BBR/FQ/FQ_CODEL + nftables flowtable + 5V main-buck (>=90%) + IBUS CURRENT_NOW + instant charging + NFC SN220 + tee-fp.
# Backs up boot_a, verifies preflight + readback SHA256. Never touches Slot B.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is '$SLOT' (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
MA=/data/local/tmp/ma
MFA=/data/local/tmp/mfa
W=/data/local/tmp/bixi-k106-full
D=/sdcard/Download/k106-full

K_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-k106-full
P_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-k102-boot-2
TREE_SHA=a34f6c2304543ed0b18391558222514a98e944f6b21c5aa36ea34a71d1d022dc
IMG_SHA=b72b358fd59c90f2e4cce2df8b74f298e7487e918a72efae79b6c888839f69cc
PATCH_SHA=028e22da7d7d3376949554cdab8e05e7183032cd457209a1a26761e8880c4297

cleanup() {
  umount "$ROOT" 2>/dev/null || true
  umount "$MA" 2>/dev/null || true
  umount "$MFA" 2>/dev/null || true
}
trap cleanup EXIT
cleanup
mkdir -p "$ROOT" "$MA" "$MFA" "$D"

mount -t vfat -o ro /dev/block/by-name/modem_a "$MA" || { echo "ABORT: cannot mount modem_a"; exit 1; }
mount -t vfat -o ro /dev/block/by-name/modemfirmware_a "$MFA" || { echo "ABORT: cannot mount modemfirmware_a"; exit 1; }
for f in adsp.mdt adsp_dtb.mdt cdsp.mdt cdsp_dtb.mdt soccp.mbn ipa_fws.mdt; do
  [ -e "$MA/image/$f" ] || { echo "ABORT: missing modem_a/image/$f"; exit 1; }
done
for f in modem.mdt modem_dtb.mdt modem_pr; do
  [ -e "$MFA/image/$f" ] || { echo "ABORT: missing modemfirmware_a/image/$f"; exit 1; }
done
echo "PREFLIGHT_MODEM_PARTITIONS_OK"
umount "$MA" 2>/dev/null || true
umount "$MFA" 2>/dev/null || true

mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W/tree"

[ -f "$D/bixi-k106-tail-tree.tar.gz" ] || curl -fSL --connect-timeout 15 "$K_BASE/bixi-k106-tail-tree.tar.gz" -o "$D/bixi-k106-tail-tree.tar.gz"
[ -f "$D/Image" ] || curl -fSL --connect-timeout 15 "$K_BASE/Image" -o "$D/Image"
[ -f "$D/patch-boot-gki" ] || curl -fSL --connect-timeout 15 "$P_BASE/patch-boot-gki" -o "$D/patch-boot-gki"
printf '%s  %s\n%s  %s\n%s  %s\n' \
  "$TREE_SHA" "$D/bixi-k106-tail-tree.tar.gz" \
  "$IMG_SHA" "$D/Image" \
  "$PATCH_SHA" "$D/patch-boot-gki" | sha256sum -c -

tar -xzf "$D/bixi-k106-tail-tree.tar.gz" -C "$W/tree"
T="$W/tree/7.3.7-devices18-bixi"
[ -d "$T/kernel" ] || { echo "BAD_TAIL_TREE"; exit 1; }
[ -f "$T/dmail/device.toml" ] || { echo "MISSING_DMAIL_TOML"; exit 1; }
[ -f "$T/fingerprint/sensor.conf" ] || { echo "MISSING_FP_CONF"; exit 1; }
[ -f "$T/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-tplg.bin" ] || { echo "MISSING_AUDIO_TPLG"; exit 1; }

FW="$ROOT/usr/lib/firmware"
FD="$T/firmware"
WLAN="$FD/ath12k/WCN7860/hw2.0"
mkdir -p "$WLAN" "$FD/qca" "$FD/qcom/sm8750/xiaomi/bixi"

copy_wlan() {
  src_name="$1"; dst_name="$2"
  if [ -r "$FW/ath12k/WCN7860/hw2.0/$src_name" ]; then
    cp -f "$FW/ath12k/WCN7860/hw2.0/$src_name" "$WLAN/$dst_name"
  elif [ -r "/vendor/firmware_mnt/image/peach/$src_name" ]; then
    cp -f "/vendor/firmware_mnt/image/peach/$src_name" "$WLAN/$dst_name"
  else
    echo "MISSING_WLAN_FW $src_name"; exit 1
  fi
  chmod 644 "$WLAN/$dst_name"
}

copy_wlan amss20.bin amss.bin
copy_wlan aux_ucode20.elf aux_ucode.bin
copy_wlan phy_ucode20.elf m3.bin
copy_wlan regdb.bin regdb.bin
copy_wlan qdss_trace_config_v2.cfg qdss.cfg
if [ -r "$FW/ath12k/WCN7860/hw2.0/bd_o8.elf" ] || [ -r "/vendor/firmware_mnt/image/peach/bd_o8.elf" ]; then
  copy_wlan bd_o8.elf board.bin
else
  copy_wlan bdwlan.elf board.bin
fi
AMSS_SZ=$(wc -c < "$WLAN/amss.bin" | tr -d ' ')
[ "$AMSS_SZ" = "6930496" ] || { echo "UNEXPECTED_AMSS_SIZE $AMSS_SZ"; exit 1; }

copy_req() {
  src="$1"; dst="$2"
  [ -r "$src" ] || { echo "MISSING_FW $src"; exit 1; }
  cp -f "$src" "$dst"
  chmod 644 "$dst"
}
copy_req "$FW/qcom/gen80000_sqe.fw" "$FD/qcom/gen80000_sqe.fw"
copy_req "$FW/qcom/gen80000_gmu.bin" "$FD/qcom/gen80000_gmu.bin"
copy_req "$FW/qcom/gen80000_aqe.fw" "$FD/qcom/gen80000_aqe.fw"
copy_req "$FW/qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn" "$FD/qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn"
copy_req "$FW/qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn" "$FD/qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn"
copy_req "$FW/qca/gngbtfw20.mbn" "$FD/qca/gngbtfw20.mbn"
copy_req "$FW/qca/gngbtnv20.bin" "$FD/qca/gngbtnv20.bin"
copy_req "$FW/regulatory.db" "$FD/regulatory.db"
copy_req "$FW/regulatory.db.p7s" "$FD/regulatory.db.p7s"

echo "Building matched K106 LZ4HC erofs tail..."
/system/bin/mkfs.erofs --quiet -b4096 -zlz4hc --all-root -T0 "$W/tail.erofs" "$W/tree"
TSZ=$(wc -c < "$W/tail.erofs" | tr -d ' ')
echo "tail size=$TSZ"
[ "$TSZ" -gt 1000000 ] && [ "$TSZ" -lt 50000000 ] || { echo "BAD_TAIL_SIZE $TSZ"; exit 1; }

cp "$D/patch-boot-gki" "$W/patch-boot-gki"
chmod 755 "$W/patch-boot-gki"

TS=$(date +%Y%m%d_%H%M%S)
BK=/sdcard/Download/bixi_boot_a_before_k106_${TS}.img
dd if=/dev/block/by-name/boot_a of="$BK" bs=1048576 count=96 2>/dev/null
sync
[ "$(wc -c < "$BK" | tr -d ' ')" = "100663296" ] || { echo "BACKUP_FAILED"; exit 1; }
echo "backup=$BK"

"$W/patch-boot-gki" "$BK" "$D/Image" "$W/boot_new.img" --tail "$W/tail.erofs"
[ "$(head -c 8 "$W/boot_new.img")" = "ANDROID!" ] || { echo "BAD_BOOT_MAGIC"; exit 1; }
[ "$(wc -c < "$W/boot_new.img" | tr -d ' ')" = "100663296" ] || { echo "BAD_BOOT_SIZE"; exit 1; }
NEW_SHA=$(sha256sum "$W/boot_new.img" | awk '{print $1}')
echo "new boot sha=$NEW_SHA"

dd if="$W/boot_new.img" of=/dev/block/by-name/boot_a bs=1048576 conv=fsync
sync
GOT=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}')
[ "$GOT" = "$NEW_SHA" ] || { echo "READBACK_MISMATCH $GOT != $NEW_SHA"; exit 1; }
echo "=== FLASH_K106_OK $GOT ==="
