#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.5 终极一键全量安装入口
# 包含：steinerd_v4 + braun_v44 + 主摄原厂19.2MHz BI_TCXO/vreg_bob2 3.296V HPM/DCG+BLC
#      双对焦马达 512 静止中点彻底静音 + 展开内屏 200ms 零花屏 + MDSS 三路复位
#      VoLTE/UCM2 + 双屏逐台ICC + PMIH0108 174.8Hz马达8波形 + 98->100% 满充
# 绝不触碰 Slot B (_b) 分区，绝不触碰 HiFi.conf，写后完整 96MiB 回读校验。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

APPLY_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2/apply_bixi_stock_tune_v44.sh"
APPLY_SHA="d2d9d7accd38e2076ab1700a48c99ad6a28cf335950a13b2013835f013a19533"
FLASH_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/bixi-cam-lp-v4/flash-bixi-cam-lp-v45.py"
FLASH_SHA="817cdce7a88b3efd2569506b3e5152f79e7fbdd3f0a08dc845791b2b3a85af18"

TMP="$(mktemp -d /tmp/bixi-install-v45.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

fetch_and_check() {
  local name="$1"
  local url="$2"
  local want="$3"
  local dst="$TMP/$name"
  curl -fSL --retry 3 --connect-timeout 15 -o "$dst" "$url"
  local got
  got="$(sha256sum "$dst" | awk '{print $1}')"
  if [ "$got" != "$want" ]; then
    echo "错误: $name SHA-256 校验失败 (期望 $want, 实际 $got)" >&2
    exit 1
  fi
}

echo "==================== [阶段 1/2] 部署全量用户态原厂融合调优 (steinerd_v4 + braun_v44 + 三摄CCM/暗角 + VoLTE + ICC + 马达8波形) ===================="
fetch_and_check "apply_bixi_stock_tune_v44.sh" "$APPLY_URL" "$APPLY_SHA"
bash "$TMP/apply_bixi_stock_tune_v44.sh"

echo ""
echo "==================== [阶段 2/2] 安全刷入 v4.5 终极内核至 boot_a (19.2MHz主摄 + 3.296V HPM + 512静音马达 + 200ms零花屏) ===================="
fetch_and_check "flash-bixi-cam-lp-v45.py" "$FLASH_URL" "$FLASH_SHA"
python3 "$TMP/flash-bixi-cam-lp-v45.py"
