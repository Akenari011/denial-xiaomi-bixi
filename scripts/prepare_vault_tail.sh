#!/usr/bin/env bash
# Prepare $PHONEWAVE_VAULT/bixi/firmware/tail/ from the device's local
# private-firmware-vault.tar.gz archive (created on-device via backup_private_vault.sh).
# Run this on a Linux workstation before running phonewave/devices/bixi/boot/build-boot.sh.
set -euo pipefail

ARCHIVE=${1:?usage: prepare_vault_tail.sh /path/to/private-firmware-vault.tar.gz [VAULT_BIXI_DIR]}
VAULT_BIXI=${2:-${PHONEWAVE_VAULT:-/mnt/development/denial-os/device-vault}/bixi}
TAIL_DIR="$VAULT_BIXI/firmware/tail"

[[ -r $ARCHIVE ]] || { echo "archive not readable: $ARCHIVE" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
tar -xzf "$ARCHIVE" -C "$WORK"

rm -rf "$TAIL_DIR"
mkdir -p   "$TAIL_DIR/ath12k/WCN7860/hw2.0"   "$TAIL_DIR/qca"   "$TAIL_DIR/qcom/sm8750/xiaomi/bixi"   "$TAIL_DIR/cirrus"

copy_req() {
  local src=$1 dst=$2
  [[ -r $src ]] || { echo "missing required firmware in archive: $src" >&2; exit 1; }
  install -m 644 "$src" "$dst"
}

# 1. Wi-Fi (WCN7860 / peach -> ath12k/WCN7860/hw2.0/)
PEACH="$WORK/vendor/firmware_mnt/image/peach"
copy_req "$PEACH/amss20.bin" "$TAIL_DIR/ath12k/WCN7860/hw2.0/amss.bin"
copy_req "$PEACH/aux_ucode20.elf" "$TAIL_DIR/ath12k/WCN7860/hw2.0/aux_ucode.bin"
copy_req "$PEACH/phy_ucode20.elf" "$TAIL_DIR/ath12k/WCN7860/hw2.0/m3.bin"
copy_req "$PEACH/regdb.bin" "$TAIL_DIR/ath12k/WCN7860/hw2.0/regdb.bin"
copy_req "$PEACH/qdss_trace_config_v2.cfg" "$TAIL_DIR/ath12k/WCN7860/hw2.0/qdss.cfg"
# Prefer bixi CN board data (bd_o8.elf); keep bd_o8gl.elf / bdwlan.elf fallback info
if [[ -r "$PEACH/bd_o8.elf" ]]; then
  install -m 644 "$PEACH/bd_o8.elf" "$TAIL_DIR/ath12k/WCN7860/hw2.0/board.bin"
elif [[ -r "$PEACH/bdwlan.elf" ]]; then
  install -m 644 "$PEACH/bdwlan.elf" "$TAIL_DIR/ath12k/WCN7860/hw2.0/board.bin"
else
  echo "missing bd_o8.elf / bdwlan.elf in $PEACH" >&2
  exit 1
fi

# 2. Bluetooth (WCN7860 -> qca/gng*)
BT_IMG="$WORK/vendor/bt_firmware/image"
shopt -s nullglob
bt_files=("$BT_IMG"/gng*)
(( ${#bt_files[@]} > 0 )) || { echo "missing gng* firmware in $BT_IMG" >&2; exit 1; }
for f in "${bt_files[@]}"; do
  install -m 644 "$f" "$TAIL_DIR/qca/$(basename "$f")"
done

# 3. Adreno 830 GPU microcode & zap shader + Iris vpu35
copy_req "$WORK/vendor/firmware/gen80000_sqe.fw" "$TAIL_DIR/qcom/gen80000_sqe.fw"
copy_req "$WORK/vendor/firmware/gen80000_gmu.bin" "$TAIL_DIR/qcom/gen80000_gmu.bin"
copy_req "$WORK/vendor/firmware/gen80000_aqe.fw" "$TAIL_DIR/qcom/gen80000_aqe.fw"
copy_req "$WORK/odm/firmware/gen80000_zap.mbn" "$TAIL_DIR/qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn"
copy_req "$WORK/odm/firmware/vpu35_4v.mbn" "$TAIL_DIR/qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn"

# 4. CS35L43 DSP speaker protection & tuning (optional until amplifier helper lands)
for f in "$WORK/odm/firmware"/cs35l43-dsp1-spk-prot* "$WORK/odm/firmware"/*-cs35l43-dsp1-spk-prot*.bin; do
  [[ -f $f ]] && install -m 644 "$f" "$TAIL_DIR/cirrus/$(basename "$f")"
done

# 5. IPA firmware (optional copy for root firmware lookup)
for f in "$WORK/vendor/firmware_mnt/image"/ipa_fws.*; do
  [[ -f $f ]] && install -m 644 "$f" "$TAIL_DIR/$(basename "$f")"
done

# Preserve raw persist speaker calibration inside private vault (never committed to git)
if [[ -d "$WORK/mnt/vendor/persist/audio" ]]; then
  mkdir -p "$VAULT_BIXI/reference/persist-audio"
  cp -a "$WORK/mnt/vendor/persist/audio/." "$VAULT_BIXI/reference/persist-audio/"
fi

(cd "$TAIL_DIR" && find . -type f ! -name SHA256SUMS -print0 | sort -z | xargs -0 sha256sum > SHA256SUMS)
echo "Prepared tail firmware in $TAIL_DIR ($(wc -l < "$TAIL_DIR/SHA256SUMS") files)."
