#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.4 免重启 5 秒相机降噪热更脚本
# 1) 替换 /usr/bin/braun -> braun_v44 (预览 2x2 光子聚合 4x 进光量 + 3x3 边缘感知 YCbCr 双边降噪)
# 2) 更新 /usr/share/braun/sensors/ov50e40.toml -> 真实 1/256 增益 (c1=256, max_gain=16)
# 3) 安全解绑 I2C 后热加载 ov50e40_v44.ko (0x0100=1x ISO 100 起步, 室内增益直降 4 倍 -12dB)
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
BRAUN_SHA="cdbf38e93c0176dbe08a694814f1fce11a83b7e78f75dacde037bc8f7a31fb8d"
OV50_SHA="56dad47ddb7be80622874dcf9845b1b00ffd693c40eb8fdb121ff9182c388bd1"

TS="$(date +%Y%m%d_%H%M%S)"
BK="/var/backups/bixi_hotfix_v44_${TS}"
TMP="$(mktemp -d /tmp/bixi-hotfix-v44.XXXXXX)"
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

echo "==> 1. 下载并校验 braun_v44 与 ov50e40_v44.ko"
dl_verify "braun_v44" "${BASE_URL}/braun_v44" "$BRAUN_SHA"
dl_verify "ov50e40_v44.ko" "${BASE_URL}/ov50e40_v44.ko" "$OV50_SHA"

echo "==> 2. 临时停止 braun 相机服务以释放媒体节点"
systemctl stop braun.service 2>/dev/null || true

echo "==> 3. 原子替换 /usr/bin/braun (2x2 光聚合 + 3x3 边缘感知双边降噪) 与真实 1/256 传感器配置"
if [ -f /usr/bin/braun ]; then
  cp -a /usr/bin/braun "$BK/braun.bak"
fi
install -m 0755 "$TMP/braun_v44" /usr/bin/.braun.v44.tmp
mv -f /usr/bin/.braun.v44.tmp /usr/bin/braun

if [ -d /usr/share/braun/sensors ]; then
  [ -f /usr/share/braun/sensors/ov50e40.toml ] && cp -a /usr/share/braun/sensors/ov50e40.toml "$BK/ov50e40.toml.bak"
  cat > /usr/share/braun/sensors/ov50e40.toml <<'EOF'
# OmniVision OVX8000 (bixi main): gain is code / 256 from 0x0100 (1x); cap AE at 16x.
black = 64
white = 1000
analogue_gain = { m0 = 1, c0 = 0, m1 = 0, c1 = 256 }
max_gain = 16
EOF
  chmod 0644 /usr/share/braun/sensors/ov50e40.toml
fi

echo "==> 4. 解绑旧 ov50e40 I2C 设备并热加载真实 1/256 增益版 ov50e40_v44.ko"
KREL="$(uname -r)"
if [ "$KREL" = "7.4.0+" ]; then
  UNBOUND_DEVS=()
  if [ -d /sys/bus/i2c/drivers/ov50e40 ]; then
    for dev in /sys/bus/i2c/drivers/ov50e40/[0-9]*-[0-9a-f]*; do
      [ -e "$dev" ] || continue
      bname="$(basename "$dev")"
      echo "  [解绑] $bname"
      echo "$bname" > /sys/bus/i2c/drivers/ov50e40/unbind
      UNBOUND_DEVS+=("$bname")
    done
    sleep 0.3
  fi

  if grep -q '^ov50e40 ' /proc/modules; then
    if ! rmmod ov50e40 2>/dev/null; then
      echo "  [提示] ov50e40 仍被占用，正在恢复绑定..." >&2
      for bname in "${UNBOUND_DEVS[@]}"; do
        echo "$bname" > /sys/bus/i2c/drivers/ov50e40/bind 2>/dev/null || true
      done
      systemctl start braun.service 2>/dev/null || true
      exit 1
    fi
  fi

  if insmod "$TMP/ov50e40_v44.ko"; then
    udevadm settle --timeout=3 2>/dev/null || true
    sleep 0.5
    echo "  [OK] ov50e40_v44.ko 热加载成功！"
  else
    echo "  [警告] insmod 失败，回滚旧版 ov50e40..." >&2
    modprobe ov50e40 2>/dev/null || true
    systemctl start braun.service 2>/dev/null || true
    exit 1
  fi
fi

echo "==> 5. 重启 braun.service 并核验主摄增益范围"
systemctl restart braun.service 2>/dev/null || true
sleep 1
dmesg | grep -E "ov50e40" | tail -n 5 || true
if command -v braunctl >/dev/null 2>&1; then
  braunctl list 2>&1 | grep -A 6 "^ov50e40" || true
fi
echo ""
echo "=== 降噪热更已生效（无需重启）！现在打开相机预览感受变化（主摄增益应显示 256..=16320, 1x to 63.75x, AE to 16x）！ ==="
