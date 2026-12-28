#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.3a 免重启 5 秒热更脚本 (自动亮度 steinerd_v4 + 主摄去竖线 ov50e40_v43.ko)
# 先安全解绑 I2C 设备释放 camss v4l2_async 引用计数，再 rmmod + insmod 热加载，失败自动回滚。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
STEINERD_SHA="9cd5365739a1eefa4416b9e69a1a164d20eeec3bfcc9f90125b9cefd14b28caa"
OV50_SHA="2247df4c5e906e18266b177725e781568ddb8f598c5c7aaf1c2547098a987647"

TS="$(date +%Y%m%d_%H%M%S)"
BK="/var/backups/bixi_hotfix_v43a_${TS}"
TMP="$(mktemp -d /tmp/bixi-hotfix-v43a.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$BK"

dl_verify() {
  local name="$1" url="$2" want="$3"
  local dst="$TMP/$name"
  echo "  [下载] $name ..."
  curl -fSL --retry 3 --connect-timeout 15 -o "$dst" "$url"
  local got
  got="$(sha256sum "$dst" | awk '{print $1}')"
  if [ "$got" != "$want" ]; then
    echo "错误: $name SHA-256 校验失败 (期望 $want, 实际 $got)" >&2
    exit 1
  fi
  echo "  [校验通过] $name (${got:0:12}...)"
}

echo "==> 1. 下载并校验 steinerd_v4 与 ov50e40_v43.ko"
dl_verify "steinerd_v4" "${BASE_URL}/steinerd_v4" "$STEINERD_SHA"
dl_verify "ov50e40_v43.ko" "${BASE_URL}/ov50e40_v43.ko" "$OV50_SHA"

echo "==> 2. 确认 steinerd_v4 已生效"
CUR_SHA="$(sha256sum /usr/bin/steinerd 2>/dev/null | awk '{print $1}' || true)"
if [ "$CUR_SHA" != "$STEINERD_SHA" ]; then
  [ -f /usr/bin/steinerd ] && cp -a /usr/bin/steinerd "$BK/steinerd.bak"
  install -m 0755 "$TMP/steinerd_v4" /usr/bin/.steinerd.v43.tmp
  mv -f /usr/bin/.steinerd.v43.tmp /usr/bin/steinerd
  systemctl restart steinerd.service
  sleep 1.5
else
  echo "  [已就位] /usr/bin/steinerd 已是最新 steinerd_v4"
fi
echo "  [OK] steinerd 状态: $(systemctl is-active steinerd.service)"
if command -v busctl >/dev/null 2>&1; then
  echo "  [实时光感 Light] $(busctl get-property net.hadess.SensorProxy /net/hadess/SensorProxy net.hadess.SensorProxy LightLevel 2>/dev/null || echo '未订阅')"
fi

echo "==> 3. 解绑旧 ov50e40 I2C 设备并热加载 ov50e40_v43.ko"
KREL="$(uname -r)"
if [ "$KREL" != "7.4.0+" ]; then
  echo "  [跳过] 当前内核为 $KREL（非 7.4.0+），请改用完整 v4.3 安装脚本。"
else
  UNBOUND_DEVS=()
  if [ -d /sys/bus/i2c/drivers/ov50e40 ]; then
    for dev in /sys/bus/i2c/drivers/ov50e40/[0-9]*-[0-9a-f]*; do
      [ -e "$dev" ] || continue
      bname="$(basename "$dev")"
      echo "  [解绑] $bname -> /sys/bus/i2c/drivers/ov50e40/unbind"
      echo "$bname" > /sys/bus/i2c/drivers/ov50e40/unbind
      UNBOUND_DEVS+=("$bname")
    done
    sleep 0.3
  fi

  if grep -q '^ov50e40 ' /proc/modules; then
    if ! rmmod ov50e40 2>/dev/null; then
      echo "  [提示] 解绑后 ov50e40 仍被进程占用，正在恢复原绑定..." >&2
      for bname in "${UNBOUND_DEVS[@]}"; do
        echo "$bname" > /sys/bus/i2c/drivers/ov50e40/bind 2>/dev/null || true
      done
      echo "  占用信息: $(grep '^ov50e40 ' /proc/modules || true)" >&2
      exit 1
    fi
  fi

  if insmod "$TMP/ov50e40_v43.ko"; then
    udevadm settle --timeout=3 2>/dev/null || true
    sleep 0.5
    echo "  [OK] ov50e40_v43.ko 热加载并自动重新绑定成功！"
  else
    echo "  [警告] insmod 失败，自动回滚旧版 ov50e40 模块..." >&2
    modprobe ov50e40 2>/dev/null || true
    exit 1
  fi
fi

echo "==> 4. 秒验日志与三摄拓扑"
dmesg | grep -E "ov50e40" | tail -n 8 || true
if command -v braunctl >/dev/null 2>&1; then
  braunctl list 2>&1 | grep -E "^(ov50e40|s5kjn5|ov32b40)|back camera|front camera|lens " || true
fi
echo ""
echo "=== 热更全部生效（无需重启）！现在可立刻测试自动亮度与 1x 主摄！ ==="
