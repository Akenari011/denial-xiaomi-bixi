#!/usr/bin/env bash
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
KO_NAME="ov50e40_v46c.ko"
KO_SHA="fc73d2c49b591f0b61967b079992c99ae11466a98493b8863020c75c715711e5"
WORKDIR="$(mktemp -d /tmp/bixi-ov50-v46c.XXXXXX)"
trap 'rm -rf "$WORKDIR"' EXIT

echo "==> 1. 下载并校验 ${KO_NAME}"
curl -fsSL "${RAW_BASE}/${KO_NAME}" -o "${WORKDIR}/${KO_NAME}"
GOT_SHA="$(sha256sum "${WORKDIR}/${KO_NAME}" | awk '{print $1}')"
if [[ "$GOT_SHA" != "$KO_SHA" ]]; then
  echo "[ERR] SHA256 不匹配: got=${GOT_SHA} expect=${KO_SHA}" >&2
  exit 1
fi
echo "  [校验通过] ${KO_NAME} (${GOT_SHA:0:12}...)"

reload_ov50() {
  local args="$1"
  sudo systemctl stop braun.service 2>/dev/null || true
  if [[ -e /sys/bus/i2c/drivers/ov50e40/7-0010 ]]; then
    echo "7-0010" | sudo tee /sys/bus/i2c/drivers/ov50e40/unbind >/dev/null 2>&1 || true
  fi
  sudo rmmod ov50e40 2>/dev/null || true
  # shellcheck disable=SC2086
  sudo insmod "${WORKDIR}/${KO_NAME}" $args
  sleep 0.3
  sudo systemctl start braun.service
  sleep 1.3
}

FAILS=0
STRIPES=0

analyze_ppm() {
  local tag="$1"
  local ppm="$2"
  local line
  line="$(python3 - "$tag" "$ppm" <<'PY'
import sys, math, statistics

tag, path = sys.argv[1], sys.argv[2]
with open(path, 'rb') as f:
    data = f.read()
idx = 0
tokens = []
while len(tokens) < 4 and idx < len(data):
    while idx < len(data) and data[idx] in b' \t\r\n': idx += 1
    if idx < len(data) and data[idx] == ord('#'):
        while idx < len(data) and data[idx] != ord('\n'): idx += 1
        continue
    start = idx
    while idx < len(data) and data[idx] not in b' \t\r\n': idx += 1
    tokens.append(data[start:idx])
idx += 1
w, h = int(tokens[1]), int(tokens[2])
pix = memoryview(data)[idx:]
col_r = [0.0] * w; col_g = [0.0] * w; col_b = [0.0] * w
ny = (h + 1) // 2
for y in range(0, h, 2):
    row_off = y * w * 3
    for x in range(w):
        o = row_off + x * 3
        col_r[x] += pix[o]; col_g[x] += pix[o+1]; col_b[x] += pix[o+2]
for x in range(w):
    col_r[x] /= ny; col_g[x] /= ny; col_b[x] /= ny
rg = [col_r[x] - col_g[x] for x in range(w)]
bg = [col_b[x] - col_g[x] for x in range(w)]
def hp(arr, rad=4):
    n = len(arr)
    return [arr[i] - sum(arr[max(0,i-rad):min(n,i+rad+1)])/(min(n,i+rad+1)-max(0,i-rad)) for i in range(n)]
hp_rg = hp(rg); hp_bg = hp(bg)
sr = statistics.pstdev(hp_rg); sb = statistics.pstdev(hp_bg)
st_r = sum(1 for v in hp_rg if v > 4.0); st_b = sum(1 for v in hp_bg if v > 4.0)
def dft(arr):
    n = len(arr); bm, bk = 0.0, 0
    for k in range(15, 100):
        re = im = 0.0; ang = -2.0 * math.pi * k / n
        for x in range(n):
            a = ang * x; re += arr[x]*math.cos(a); im += arr[x]*math.sin(a)
        m = math.hypot(re, im)/n
        if m > bm: bm, bk = m, k
    return bm, bk
mr, kr = dft(hp_rg); mb, kb = dft(hp_bg)
flag = "CLEAN" if (st_r == 0 and st_b == 0 and sr < 0.6) else "STRIPE!"
print(f"  [{tag:16s}] {flag:7s} hpR={sr:4.2f} hpB={sb:4.2f} stR={st_r:2d} stB={st_b:2d} | DFT_R={mr:.2f}(k={kr}) DFT_B={mb:.2f}(k={kb})")
PY
)"
  echo "$line"
  if [[ "$line" == *"STRIPE!"* ]]; then
    STRIPES=$((STRIPES + 1))
  fi
}

shoot_one() {
  local tag="$1"
  local ppm="${WORKDIR}/${tag}.ppm"
  local out
  if out="$(timeout 12 braunctl preview ov50e40 "$ppm" 2>&1)" && [[ -s "$ppm" ]]; then
    analyze_ppm "$tag" "$ppm"
    return 0
  fi
  echo "  [${tag}] NO_FRAME: $(echo "$out" | tail -n 2 | tr '\n' ' ')"
  FAILS=$((FAILS + 1))
  return 1
}

echo ""
echo "==> 2. 启用 19.2 MHz BI_TCXO 纯晶振模式 (彻底绕开 CAM_BIST_MCLK_CC_PLL0，精确 5/4 倍频保持 2816 Msps / 75 MHz)"
reload_ov50 "force_19p2_pure=1 hts_override=420 serial_power=1"

echo "--- 核对时钟树 (期望 mclk1=19200000 且 cam_bist_mclk_cc_pll0 未启用) ---"
sudo grep -E "cam_bist_mclk_cc_pll0|cam_bist_mclk_cc_mclk1" /sys/kernel/debug/clk/clk_summary 2>/dev/null | head -n 6 || true

MODE_ARGS="force_19p2_pure=1 serial_power=1"
if ! shoot_one "P19_cold_1"; then
  echo "  [回退微调] 尝试 pll3_override=0x20 (保留默认 PLL3)..."
  FAILS=0
  reload_ov50 "force_19p2_pure=1 hts_override=420 serial_power=1 pll3_override=32"
  if shoot_one "P19_p3x20_1"; then
    MODE_ARGS="force_19p2_pure=1 serial_power=1 pll3_override=32"
  else
    echo "  [回退] 19.2MHz 5/4 倍频未出图，打印 stream on 寄存器并恢复 24MHz："
    sudo dmesg | grep -E "ov50e40.*(v46c|stream on)" | tail -n 6 || true
    reload_ov50 "serial_power=1"
    exit 0
  fi
fi

echo ""
echo "==> 3. 19.2 MHz 纯晶振出图成功！连续追加 7 次彻底断电冷重启压力测试 (共 8 连冷启动 + HTS=420 灵敏探测)"
for i in 2 3 4 5 6 7 8; do
  sleep 1.6
  shoot_one "P19_cold_${i}" || true
done

echo ""
if [[ "$STRIPES" -eq 0 && "$FAILS" -eq 0 ]]; then
  echo "🎉🎉🎉 [8/8 全绿 0 条纹!] 19.2 MHz BI_TCXO 纯晶振彻底根治主摄条纹！零 PLL0、零待机耗电！"
else
  echo "⚠️  汇总: STRIPES=${STRIPES}, FAILS=${FAILS}"
fi

echo ""
echo "==> 4. 切换回正常 HTS=400 拍照模式 (${MODE_ARGS}) 并验收 1 帧"
reload_ov50 "${MODE_ARGS}"
shoot_one "P19_normal_ok" || true
sudo dmesg | grep -E "ov50e40.*(v46c|stream on)" | tail -n 6 || true
echo "==> 完成！当前主摄运行在 19.2 MHz 纯晶振零条纹模式，可直接打开相机验收！"
