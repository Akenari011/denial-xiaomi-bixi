#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.4 一键全量安装入口 (steinerd_v4 + braun_v44 低噪预览 + OVX8000 真实 1/256 增益 + 展开 200ms 零花屏)
# 绝不触碰 Slot B (_b) 分区，绝不触碰 HiFi.conf，写后完整 96MiB 回读校验。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

APPLY_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2/apply_bixi_stock_tune_v44.sh"
APPLY_SHA="d2d9d7accd38e2076ab1700a48c99ad6a28cf335950a13b2013835f013a19533"
FLASH_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/bixi-cam-lp-v4/flash-bixi-cam-lp-v44.py"
FLASH_SHA="15e0cd7612fec57c2ccd6368aeb6789e1e212bf5671765eaab6f9a000d010f8f"

TMP="$(mktemp -d /tmp/bixi-install-v44.XXXXXX)"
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

echo "==================== [阶段 1/2] 部署 v4.4 全量用户态调优 (steinerd_v4 + braun_v44 低噪预览 + 1/256 真实增益) ===================="
fetch_and_check "apply_bixi_stock_tune_v44.sh" "$APPLY_URL" "$APPLY_SHA"
bash "$TMP/apply_bixi_stock_tune_v44.sh"

echo ""
echo "==================== [阶段 2/2] 安全刷入 v4.4 终极内核至 boot_a (1/256 OVX8000 驱动 + 展开 200ms 零花屏) ===================="
fetch_and_check "flash-bixi-cam-lp-v44.py" "$FLASH_URL" "$FLASH_SHA"
python3 "$TMP/flash-bixi-cam-lp-v44.py"
