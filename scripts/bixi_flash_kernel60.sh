#!/system/bin/sh
# Flash bixi-kernel-60 (bixi-kernel-60 @ 84e14e1f2, CI run 50979839026):
#   - fix-46 display (XR24 scanout, PHY reset, PLL restore, brightness)
#   - outer panel qcom,te-source = mdp_vsync_s (120 FPS, no red ghosting)
#   - DSI_CTRL_CMD_MODE_EN + CMD_DMA_DONE restore after link reset (1st-try boot)
#   - cover Goodix touchscreen-size-x=<1209> y=<1393> (stock max 1208x1392)
#   - WCN7860 PCIe wait before MDSS takeover + cover touch 180 deg invert (+ Goodix GF3626 fingerprint: tee-fp, QCOMTEE=y, NO QSEECOM_APP + battmgr false-charging fix)
#   - modem MPSS/rmtfs/IPA (guarded by modem-setup ipa_expected)
# Pre-flight verifies modem_a/modemfirmware_a BEFORE touching boot_a,
# preserves the exact 6-file prepare_vault_tail.sh Wi-Fi mapping, backs up boot_a,
# and verifies readback SHA256.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
MA=/data/local/tmp/ma
MFA=/data/local/tmp/mfa
W=/data/local/tmp/bixi-kernel-60
TREE_SHA=67c0b2a45ab952832c39b5aec2972034cc06296bef64e46412c5d84201f1c8ad
IMG_SHA=f49abe69f1cc59e1142e4cde7f5c1cb98fae0974e8fbfd3ea098cebfe15b5b23
PATCH_SHA=872dc56cdfcc6a066648e88d90092390814d8b158f7b97dfe2d1293427777817
TREE_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-tail-base
K_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-kernel-60

cleanup() {
  umount "$ROOT" 2>/dev/null || true
  umount "$MA" 2>/dev/null || true
  umount "$MFA" 2>/dev/null || true
}
trap cleanup EXIT
cleanup
mkdir -p "$ROOT" "$MA" "$MFA"

# Pre-flight: verify Slot A stock partitions satisfy stock-firmware.conf required=
# so phone-init will NOT drop into rescue mode after flashing.
mount -t vfat -o ro /dev/block/by-name/modem_a "$MA" || { echo "ABORT: cannot mount modem_a"; exit 1; }
mount -t vfat -o ro /dev/block/by-name/modemfirmware_a "$MFA" || { echo "ABORT: cannot mount modemfirmware_a"; exit 1; }
for f in adsp.mdt adsp_dtb.mdt cdsp.mdt cdsp_dtb.mdt soccp.mbn ipa_fws.mdt; do
  [ -e "$MA/image/$f" ] || { echo "ABORT: missing modem_a/image/$f"; exit 1; }
done
for f in modem.mdt modem_dtb.mdt modem_pr; do
  [ -e "$MFA/image/$f" ] || { echo "ABORT: missing modemfirmware_a/image/$f"; exit 1; }
done
[ -e "$MA/image/gfbixi.b00" ] && echo "PREFLIGHT: gfbixi.b00 present in modem_a" || echo "PREFLIGHT WARN: gfbixi.b00 missing"
echo "PREFLIGHT_MODEM_PARTITIONS_OK"
umount "$MA" 2>/dev/null || true
umount "$MFA" 2>/dev/null || true

mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W/tree"

curl -fL "$TREE_BASE/bixi-tail-tree.tar.gz" -o "$W/tree.tar.gz"
echo "$TREE_SHA  $W/tree.tar.gz" | sha256sum -c -
tar -xzf "$W/tree.tar.gz" -C "$W/tree"
T="$W/tree/7.3.7-devices18-bixi"
[ -d "$T/kernel" ] || { echo "BAD_TAIL_TREE"; exit 1; }
[ -f "$T/dmail/device.toml" ] || { echo "MISSING_DMAIL_TOML"; exit 1; }
[ -f "$T/fingerprint/sensor.conf" ] || { echo "MISSING_FP_CONF"; exit 1; }
[ -f "$T/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-tplg.bin" ] || { echo "MISSING_AUDIO_TPLG"; exit 1; }

FW="$ROOT/usr/lib/firmware"
D="$T/firmware"
WLAN="$D/ath12k/WCN7860/hw2.0"
mkdir -p "$WLAN" "$D/qca" "$D/qcom/sm8750/xiaomi/bixi"

copy_wlan() {
  src_name="$1"
  dst_name="$2"
  if [ -r "$FW/ath12k/WCN7860/hw2.0/$src_name" ]; then
    cp -f "$FW/ath12k/WCN7860/hw2.0/$src_name" "$WLAN/$dst_name"
  elif [ -r "/vendor/firmware_mnt/image/peach/$src_name" ]; then
    cp -f "/vendor/firmware_mnt/image/peach/$src_name" "$WLAN/$dst_name"
  else
    echo "MISSING_WLAN_FW $src_name"
    exit 1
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
AMSS_SZ=$(wc -c < "$WLAN/amss.bin")
[ "$AMSS_SZ" = "6930496" ] || { echo "UNEXPECTED_AMSS_SIZE $AMSS_SZ (expected 6930496)"; exit 1; }
sha256sum "$WLAN"/*

copy_req() {
  src="$1"; dst="$2"
  [ -r "$src" ] || { echo "MISSING_FW $src"; exit 1; }
  cp -f "$src" "$dst"
  chmod 644 "$dst"
}
copy_req "$FW/qcom/gen80000_sqe.fw" "$D/qcom/gen80000_sqe.fw"
copy_req "$FW/qcom/gen80000_gmu.bin" "$D/qcom/gen80000_gmu.bin"
copy_req "$FW/qcom/gen80000_aqe.fw" "$D/qcom/gen80000_aqe.fw"
copy_req "$FW/qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn" "$D/qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn"
copy_req "$FW/qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn" "$D/qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn"
copy_req "$FW/qca/gngbtfw20.mbn" "$D/qca/gngbtfw20.mbn"
copy_req "$FW/qca/gngbtnv20.bin" "$D/qca/gngbtnv20.bin"
copy_req "$FW/regulatory.db" "$D/regulatory.db"
copy_req "$FW/regulatory.db.p7s" "$D/regulatory.db.p7s"

echo "building phonewave-style LZ4HC erofs tail from $W/tree..."
/system/bin/mkfs.erofs --quiet -b4096 -zlz4hc --all-root -T0 "$W/tail.erofs" "$W/tree"
TSZ=$(wc -c < "$W/tail.erofs")
echo "tail size=$TSZ"
[ "$TSZ" -gt 1000000 ] && [ "$TSZ" -lt 50000000 ] || { echo "BAD_TAIL_SIZE $TSZ"; exit 1; }

curl -fL "$K_BASE/Image" -o "$W/Image"
curl -fL "$K_BASE/patch-boot-gki" -o "$W/patch-boot-gki"
echo "$IMG_SHA  $W/Image" | sha256sum -c -
echo "$PATCH_SHA  $W/patch-boot-gki" | sha256sum -c -
chmod 755 "$W/patch-boot-gki"

TS=$(date +%Y%m%d_%H%M%S)
BK=/sdcard/Download/bixi_boot_a_before_kernel60_${TS}.img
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
