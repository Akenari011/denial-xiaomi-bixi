#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.6 终极全量一键安装入口
# 核心修复：
#   1. vreg_s7i_1p2 锁 HPM/PWM + 绑定 vdd-l1-supply (对齐上游 sm8750-mtp 与小米原厂 smpi7) -> 彻底根治主摄 2.34kHz/80行 竖线
#   2. 主摄 DT 固化稳定 24 MHz/1408 MHz + 原厂 DCG(0x3506) + BLC(0x4012=0x8c) + Group-0 Hold + 1/256 增益
#   3. 内屏亮屏移除打断 HS DSC 帧的 LP-BTA 探针 + 0x51=0 前置于 Display On + 运行时可调 bl_delay_ms/defer_display_on
#   4. 保留 steinerd_v5 (动态扣内屏漏光+展开放桌面不掉暗)、双镜头 GT9764 512 静音阻尼、vreg_bob2 合法 HPM、VoLTE、ICC、8波形马达、JEITA 满充
# 绝对红线：绝不触碰任何 Slot B (_b) 分区，绝不触碰 HiFi.conf，保留 clk_ignore_unused pd_ignore_unused，写后完整 96 MiB 回读校验。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

APPLY_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2/apply_bixi_stock_tune_v46.sh"
APPLY_SHA="a244edab30b9796700013ab197870ce2f60e432da7e4515165bb982eeed49e3e"
FLASH_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/bixi-cam-lp-v4/flash-bixi-cam-lp-v46.py"
FLASH_SHA="91e88b96647f70ac0535282f07324f6c35cd3791233b7195d2ca130c545e03ae"

TMP="$(mktemp -d /tmp/bixi-install-v46.XXXXXX)"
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

echo "==================== [阶段 1/2] 部署 v4.6 全量用户态调优 (steinerd_v5 + braun_v44 + 三摄CCM/暗角 + VoLTE + ICC + 马达8波形) ===================="
fetch_and_check "apply_bixi_stock_tune_v46.sh" "$APPLY_URL" "$APPLY_SHA"
bash "$TMP/apply_bixi_stock_tune_v46.sh"

echo ""
echo "==================== [阶段 2/2] 安全刷入 v4.6 终极内核至 boot_a (s7i HPM根治主摄竖线 + 内屏免BTA防花屏 + 静音马达) ===================="
fetch_and_check "flash-bixi-cam-lp-v46.py" "$FLASH_URL" "$FLASH_SHA"
python3 "$TMP/flash-bixi-cam-lp-v46.py"
