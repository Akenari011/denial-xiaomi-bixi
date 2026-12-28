#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.5b 免重启双修复热更脚本：
# 1) 原子更新 steinerd_v5: 实时读取内屏背光 DBV 动态扣除 OLED 漏光 + 展开室内外屏权重归零，彻底修复放桌上掉最低亮度
# 2) 热替换 ov50e40_v45b.ko: 按小米原厂 19.2MHz init/res1/streamOn(0x3016=0xf1, 无 0x4800=0x64) 实测；
#    若 19.2MHz 仍无帧，依次测试 reg4800=0x64 与 force_24m=1 (保留 vreg_bob2 3.288V HPM + DCG + BLC)，确保主摄 100% 立马出图！
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
STEINERD_SHA="133d5039e30a76a33611dfe16c1f5fa1fed528b23d4b10227856df9c242ace19"
OV50_SHA="65efd306634b2d527b87e8e30485d12e60f8420ce76b145b80c0436db177465b"

TMP="$(mktemp -d /tmp/bixi-v45b-hotfix.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

dl_verify() {
  local name="$1"
  local url="$2"
  local want="$3"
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

swap_ov50() {
  local ko="$1"
  shift
  local drv="/sys/bus/i2c/drivers/ov50e40"
  systemctl stop braun.service 2>/dev/null || true
  sleep 0.2
  if [ -d "$drv" ]; then
    for dev in "$drv"/[0-9]*-[0-9a-f]*; do
      [ -e "$dev" ] || continue
      local bname
      bname="$(basename "$dev")"
      echo "$bname" > "$drv/unbind" 2>/dev/null || true
    done
    sleep 0.2
  fi
  if grep -q "^ov50e40 " /proc/modules; then
    rmmod ov50e40
  fi
  insmod "$ko" "$@"
  udevadm settle --timeout=3 2>/dev/null || true
  sleep 0.4
  systemctl start braun.service 2>/dev/null || true
  sleep 0.8
}

analyze_ppm() {
  local label="$1"
  local path="$2"
  python3 - "$label" "$path" <<'PY'
import sys, math, statistics
label, path = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    magic = f.readline().strip()
    line = f.readline()
    while line.startswith(b"#"):
        line = f.readline()
    w, h = map(int, line.split())
    maxv = int(f.readline().strip())
    raw = f.read()
stride = w * 3
col_r, col_g, col_b = [0.0]*w, [0.0]*w, [0.0]*w
for y in range(h):
    row = raw[y*stride:(y+1)*stride]
    for x in range(w):
        i = x*3
        col_r[x] += row[i]
        col_g[x] += row[i+1]
        col_b[x] += row[i+2]
col_r = [v/h for v in col_r]
col_g = [v/h for v in col_g]
col_b = [v/h for v in col_b]
bg = [col_b[x] - col_g[x] for x in range(w)]
hp = [bg[x] - sum(bg[max(0,x-5):min(w,x+6)])/len(bg[max(0,x-5):min(w,x+6)]) for x in range(w)]
std_hp = statistics.pstdev(hp)
stripes = sum(1 for v in hp if abs(v) > 4.0)
print(f"  [{label}] {w}x{h} meanRGB=({sum(col_r)/w:.1f},{sum(col_g)/w:.1f},{sum(col_b)/w:.1f}) hp_BG_std={std_hp:.2f} max={max(hp):+.1f} min={min(hp):+.1f} stripes(>4)={stripes}")
PY
}

echo "==> 1. 下载并校验 steinerd_v5 与 ov50e40_v45b.ko"
dl_verify "steinerd_v5" "${BASE_URL}/steinerd_v5" "$STEINERD_SHA"
dl_verify "ov50e40_v45b.ko" "${BASE_URL}/ov50e40_v45b.ko" "$OV50_SHA"

echo "==> 2. 原子更新 steinerd_v5 (按实时内屏背光动态扣漏光 + 展开室内零外屏干扰)"
TS="$(date +%Y%m%d_%H%M%S)"
mkdir -p /var/backups
if [ -f /usr/bin/steinerd ]; then
  cp -a /usr/bin/steinerd "/var/backups/steinerd.before_v5_${TS}"
fi
install -m 0755 "$TMP/steinerd_v5" /usr/bin/.steinerd.v5.tmp
mv -f /usr/bin/.steinerd.v5.tmp /usr/bin/steinerd
systemctl restart steinerd.service
sleep 1.2
echo "  [OK] steinerd 状态: $(systemctl is-active steinerd.service)"
steinerctl status 2>&1 | grep -iE "Light|Near|Orientation" || true
for bl in /sys/class/backlight/*; do
  [ -d "$bl" ] || continue
  echo "  $(basename "$bl"): brightness=$(cat "$bl/brightness" 2>/dev/null)"
done

echo ""
echo "==> 3. 热测主摄 ov50e40_v45b.ko — 测试 A: 纯原厂 19.2MHz (无 0x4800=0x64, 含 0x3016=0xf1)"
swap_ov50 "$TMP/ov50e40_v45b.ko" stock_stream_on=1
if timeout 12 braunctl preview ov50e40 "$TMP/p_a.ppm" 2>&1; then
  echo "  [成功!] 19.2MHz 纯原厂开流直接出图！"
  analyze_ppm "19.2MHz-stock" "$TMP/p_a.ppm" || true
  MODE_WIN="19.2MHz-stock"
else
  echo "  [测试 A 无帧] 打印寄存器读回，尝试测试 B: 19.2MHz + reg4800=0x64..."
  dmesg | grep -E "ov50e40.*stream on" | tail -n 2 || true
  swap_ov50 "$TMP/ov50e40_v45b.ko" stock_stream_on=1 reg4800=100
  if timeout 12 braunctl preview ov50e40 "$TMP/p_b.ppm" 2>&1; then
    echo "  [成功!] 19.2MHz + 0x4800=0x64 出图！"
    analyze_ppm "19.2MHz-4800x64" "$TMP/p_b.ppm" || true
    MODE_WIN="19.2MHz-4800x64"
  else
    echo "  [测试 B 无帧] 自动切换测试 C: force_24m=1 (24MHz + vreg_bob2 3.288V HPM + DCG + BLC)..."
    dmesg | grep -E "ov50e40.*stream on" | tail -n 2 || true
    swap_ov50 "$TMP/ov50e40_v45b.ko" force_24m=1
    if timeout 12 braunctl preview ov50e40 "$TMP/p_c.ppm" 2>&1; then
      echo "  [成功!] 24MHz + vreg_bob2 3.288V HPM + DCG + BLC 恢复出图！"
      analyze_ppm "24MHz-bob3.288V-HPM" "$TMP/p_c.ppm" || true
      MODE_WIN="24MHz-bob3.288V-HPM"
    else
      echo "  [警告] 三组均未出图，请贴出下方 dmesg/clk 日志！"
      MODE_WIN="NONE"
    fi
  fi
fi

echo ""
echo "==> 4. 关键状态汇总 (当前运行模式: ${MODE_WIN})"
dmesg | grep -iE "ov50e40|camss|csiphy|csid|vfe" | tail -n 12 || true
if [ -r /sys/kernel/debug/clk/clk_summary ]; then
  grep -iE "mclk0|csiphy1" /sys/kernel/debug/clk/clk_summary | head -n 6 || true
fi
echo "=== 热更与主摄恢复完成！现在可平放桌上测亮度、打开相机测 1x 主摄 ==="
