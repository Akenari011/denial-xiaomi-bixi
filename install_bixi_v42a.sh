#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.2 一键全量安装入口 (用户态全套原厂调优 + 安全刷入 Slot-A 内核)
# 绝不触碰 Slot B (_b) 分区，绝不触碰 HiFi.conf，写后完整 96MiB 回读校验。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

APPLY_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2/apply_bixi_stock_tune_v42a.sh"
APPLY_SHA="bc4ada5186e423333892cee1dc8a7f576c61a6538281ded00c70e8ad84715ff5"
FLASH_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/bixi-cam-lp-v4/flash-bixi-cam-lp-v42.py"
FLASH_SHA="d26e755397665eca805bbf4b4d6dc2bf5f4616561f5567bba6cc3229a2c23070"

TMP="$(mktemp -d /tmp/bixi-install-v42.XXXXXX)"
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

echo "==================== [阶段 1/2] 部署 v4.2 全量用户态原厂融合调优 ===================="
fetch_and_check "apply_bixi_stock_tune_v42a.sh" "$APPLY_URL" "$APPLY_SHA"
bash "$TMP/apply_bixi_stock_tune_v42a.sh"

echo ""
echo "==================== [阶段 2/2] 安全刷入 v4.2 终极内核至 boot_a ===================="
fetch_and_check "flash-bixi-cam-lp-v42.py" "$FLASH_URL" "$FLASH_SHA"
python3 "$TMP/flash-bixi-cam-lp-v42.py"
