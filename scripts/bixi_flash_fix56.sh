#!/system/bin/sh
# Flash bixi-fix-56 (bixi-display-fix56 @ 60f3d3a44, CI 50876739426):
#   1. Route outer panel &mdss_dsi1_out qcom,te-source = mdp_vsync_s
#      (fixes 59.9 ms / 16.7 FPS TE_WAIT_MS stall on DSI-2).
#   2. Restore DSI_CTRL_CMD_MODE_EN and unmask CMD_DMA_DONE IRQ after
#      dsi_host_reset_link() (fixes ctrl=0x1f1/0x131 retry failure).
#   3. Set cover Goodix touchscreen-size-x=<1209> y=<1393> (stock max 1208x1392).
#   4. Wait for WCN7860 PCIe (17cb:110e) before MDSS takeover reset (fixes shared vreg_l3g_1p2 race).
#   5. Invert cover Goodix touch X and Y (180 deg rotation).
# Rebuilds the verified Wi-Fi/GPU/VPU/BT tail using the exact prepare_vault_tail.sh
# 6-file WLAN mapping, backs up boot_a first, and verifies readback SHA256.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi-fix-56
TREE_SHA=b73a7591784dcf6d6670132b134bcbb4583e7cb189b89e763e9f085ba0ebbfc0
IMG_SHA=56e4116badb6b8fb620294151b71c0b39ff79ec41fd0c0f85160157086609496
PATCH_SHA=872dc56cdfcc6a066648e88d90092390814d8b158f7b97dfe2d1293427777817
TREE_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-tail-base
K_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-fix-56

cleanup() { umount "$ROOT" 2>/dev/null || true; }
trap cleanup EXIT
cleanup
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W/tree"

curl -fL "$TREE_BASE/bixi-tail-old-tree.tar.gz" -o "$W/tree.tar.gz"
echo "$TREE_SHA  $W/tree.tar.gz" | sha256sum -c -
tar -xzf "$W/tree.tar.gz" -C "$W/tree"
T="$W/tree/7.3.7-devices18-bixi"
[ -d "$T/kernel" ] || { echo "BAD_TAIL_TREE"; exit 1; }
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
BK=/sdcard/Download/bixi_boot_a_before_fix56_${TS}.img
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
