#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.5a 终极一键全量安装入口 (修复 v4.5 vreg_bob2 步进网格与面板 LP 归零)
# 绝不触碰 Slot B (_b) 分区，绝不触碰 HiFi.conf，写后完整 96MiB 回读校验。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

APPLY_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2/apply_bixi_stock_tune_v44.sh"
APPLY_SHA="d2d9d7accd38e2076ab1700a48c99ad6a28cf335950a13b2013835f013a19533"
FLASH_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/bixi-cam-lp-v4/flash-bixi-cam-lp-v45a.py"
FLASH_SHA="47ea966c5ecd1d5ec02f33dd15bf36ae33e5edd44602671c9318348da76d1b2b"

TMP="$(mktemp -d /tmp/bixi-install-v45a.XXXXXX)"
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
echo "==================== [阶段 2/2] 安全刷入 v4.5a 修复版终极内核至 boot_a (bob2 3.288-3.320V HPM + 19.2MHz主摄 + 512静音马达 + LP防花屏) ===================="
fetch_and_check "flash-bixi-cam-lp-v45a.py" "$FLASH_URL" "$FLASH_SHA"
python3 "$TMP/flash-bixi-cam-lp-v45a.py"
