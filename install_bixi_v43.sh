#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.3 一键全量安装入口 (steinerd_v4 + 全套原厂调优 + 安全刷入 v4.3 Slot-A 内核)
# 绝不触碰 Slot B (_b) 分区，绝不触碰 HiFi.conf，写后完整 96MiB 回读校验。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

APPLY_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2/apply_bixi_stock_tune_v43.sh"
APPLY_SHA="9a7047bf4a2286965aba1d65b8fb7034ca2d61bee87b454c9a6c57e2d3363402"
FLASH_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/bixi-cam-lp-v4/flash-bixi-cam-lp-v43.py"
FLASH_SHA="453d730467ca165297b1784197455988a326b4172cebafdff1660ea20e4a6cd5"

TMP="$(mktemp -d /tmp/bixi-install-v43.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

fetch_and_check() {
  local name="$1" url="$2" want="$3"
  local dst="$TMP/$name"
  curl -fSL --retry 3 --connect-timeout 15 -o "$dst" "$url"
  local got
  got="$(sha256sum "$dst" | awk '{print $1}')"
  if [ "$got" != "$want" ]; then
    echo "错误: $name SHA-256 校验失败 (期望 $want, 实际 $got)" >&2
    exit 1
  fi
}

echo "==================== [阶段 1/2] 部署 v4.3 全量用户态调优 (含 steinerd_v4 自动亮度修复) ===================="
fetch_and_check "apply_bixi_stock_tune_v43.sh" "$APPLY_URL" "$APPLY_SHA"
bash "$TMP/apply_bixi_stock_tune_v43.sh"

echo ""
echo "==================== [阶段 2/2] 安全刷入 v4.3 终极内核至 boot_a (OVX8000 原厂校准 + 展开 200ms 零花屏) ===================="
fetch_and_check "flash-bixi-cam-lp-v43.py" "$FLASH_URL" "$FLASH_SHA"
python3 "$TMP/flash-bixi-cam-lp-v43.py"
