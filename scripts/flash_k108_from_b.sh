#!/system/bin/sh
# Flash K108 full matched kernel (Image + matched 7.3.7-devices18-bixi tail.erofs) from Slot B HyperOS.
# Includes: dispcc-sm8750 mdss_gdsc/mdss_int2_gdsc remove HW_CTRL_SKIP_DIS + dsi_phy pll_init pm_runtime guard
# + K107 boot display MDSS GDSC power-cycle + unconditional DSI PHY vdds cold-cycle + DSI link reset diagnostics
# + BBR/FQ/FQ_CODEL + nftables flowtable + 5V main-buck (>=90%) + IBUS CURRENT_NOW + instant charging + NFC SN220 + tee-fp.
# Backs up boot_a with SHA256, verifies preflight + readback SHA256, auto-rolls back boot_a on write/verify failure. Never touches Slot B.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is '$SLOT' (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
MA=/data/local/tmp/ma
MFA=/data/local/tmp/mfa
W=/data/local/tmp/bixi-k108-full
D=/sdcard/Download/k108-full

K_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-k108-full
P_BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-k102-boot-2
TREE_SHA=10f7ef1608d88ee7b8cc6cbdd875938860f36056def5471220c6bcb3ed790523
IMG_SHA=3fe121543bb4850c0f33f60c189a448242c095eae98816ff7d71a1b19a5d0f47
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

[ -f "$D/bixi-k108-tail-tree.tar.gz" ] || curl -fSL --connect-timeout 15 "$K_BASE/bixi-k108-tail-tree.tar.gz" -o "$D/bixi-k108-tail-tree.tar.gz"
[ -f "$D/Image" ] || curl -fSL --connect-timeout 15 "$K_BASE/Image" -o "$D/Image"
[ -f "$D/patch-boot-gki" ] || curl -fSL --connect-timeout 15 "$P_BASE/patch-boot-gki" -o "$D/patch-boot-gki"
printf '%s  %s\n%s  %s\n%s  %s\n' \
  "$TREE_SHA" "$D/bixi-k108-tail-tree.tar.gz" \
  "$IMG_SHA" "$D/Image" \
  "$PATCH_SHA" "$D/patch-boot-gki" | sha256sum -c -

tar -xzf "$D/bixi-k108-tail-tree.tar.gz" -C "$W/tree"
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

echo "Building matched K108 LZ4HC erofs tail..."
/system/bin/mkfs.erofs --quiet -b4096 -zlz4hc --all-root -T0 "$W/tail.erofs" "$W/tree"
TSZ=$(wc -c < "$W/tail.erofs" | tr -d ' ')
echo "tail size=$TSZ"
[ "$TSZ" -gt 1000000 ] && [ "$TSZ" -lt 50000000 ] || { echo "BAD_TAIL_SIZE $TSZ"; exit 1; }

cp "$D/patch-boot-gki" "$W/patch-boot-gki"
chmod 755 "$W/patch-boot-gki"

TS=$(date +%Y%m%d_%H%M%S)
BK=/sdcard/Download/bixi_boot_a_before_k108_${TS}.img
dd if=/dev/block/by-name/boot_a of="$BK" bs=1048576 count=96 2>/dev/null
sync
[ "$(wc -c < "$BK" | tr -d ' ')" = "100663296" ] || { echo "BACKUP_FAILED"; exit 1; }
BK_SHA=$(sha256sum "$BK" | awk '{print $1}')
[ -n "$BK_SHA" ] || { echo "BACKUP_SHA_FAILED"; exit 1; }
echo "backup=$BK"
echo "backup sha=$BK_SHA"

"$W/patch-boot-gki" "$BK" "$D/Image" "$W/boot_new.img" --tail "$W/tail.erofs"
[ "$(head -c 8 "$W/boot_new.img")" = "ANDROID!" ] || { echo "BAD_BOOT_MAGIC"; exit 1; }
[ "$(wc -c < "$W/boot_new.img" | tr -d ' ')" = "100663296" ] || { echo "BAD_BOOT_SIZE"; exit 1; }
NEW_SHA=$(sha256sum "$W/boot_new.img" | awk '{print $1}')
[ -n "$NEW_SHA" ] || { echo "NEW_BOOT_SHA_FAILED"; exit 1; }
echo "new boot sha=$NEW_SHA"

rollback_boot_a() {
  reason="$1"
  echo "FLASH_ERROR: $reason"
  echo "AUTO_ROLLBACK: verifying backup $BK before restoring /dev/block/by-name/boot_a..."
  BK_CHECK=$(sha256sum "$BK" 2>/dev/null | awk '{print $1}' || true)
  if [ "$BK_CHECK" != "$BK_SHA" ]; then
    echo "AUTO_ROLLBACK_FAILED: backup checksum mismatch ($BK_CHECK != $BK_SHA)"
    exit 1
  fi
  echo "AUTO_ROLLBACK: writing $BK back to /dev/block/by-name/boot_a..."
  RB_DD_RC=0
  dd if="$BK" of=/dev/block/by-name/boot_a bs=1048576 count=96 conv=fsync || RB_DD_RC=$?
  sync
  RB_GOT=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}' || true)
  if [ "$RB_DD_RC" = "0" ] && [ "$RB_GOT" = "$BK_SHA" ]; then
    echo "AUTO_ROLLBACK_OK: boot_a restored and verified ($RB_GOT)"
  else
    echo "AUTO_ROLLBACK_FAILED: dd_rc=$RB_DD_RC readback=$RB_GOT expected=$BK_SHA"
  fi
  exit 1
}

DD_RC=0
dd if="$W/boot_new.img" of=/dev/block/by-name/boot_a bs=1048576 count=96 conv=fsync || DD_RC=$?
sync
if [ "$DD_RC" != "0" ]; then
  rollback_boot_a "dd write to boot_a failed (rc=$DD_RC)"
fi

GOT=$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}' || true)
if [ "$GOT" != "$NEW_SHA" ]; then
  rollback_boot_a "READBACK_MISMATCH $GOT != $NEW_SHA"
fi

echo "=== FLASH_K108_OK $GOT ==="
echo "backup_file=$BK"
echo "backup_sha256=$BK_SHA"
echo "new_boot_a_sha256=$NEW_SHA"
cat <<EOF
manual_rollback_cmd:
su -c 'set -eu; [ "\$(getprop ro.boot.slot_suffix)" = "_b" ] || { echo ABORT_NOT_SLOT_B; exit 1; }; echo "$BK_SHA  $BK" | sha256sum -c -; dd if="$BK" of=/dev/block/by-name/boot_a bs=1048576 count=96 conv=fsync; sync; set -- \$(dd if=/dev/block/by-name/boot_a bs=1048576 count=96 2>/dev/null | sha256sum); [ "\$1" = "$BK_SHA" ] && echo "ROLLBACK_OK \$1" || { echo "ROLLBACK_MISMATCH \$1 != $BK_SHA"; exit 1; }'
EOF
