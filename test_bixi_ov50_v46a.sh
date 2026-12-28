#!/usr/bin/env bash
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
KO_NAME="ov50e40_v46a.ko"
KO_SHA="47a066fe4997551ea9bfc9ddfe662e2b0f639b9b3d893107501c10da2da7c82e"
WORKDIR="$(mktemp -d /tmp/bixi-ov50-v46a.XXXXXX)"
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

analyze_ppm() {
  local tag="$1"
  local ppm="$2"
  python3 - "$tag" "$ppm" <<'PY'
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
}

shoot_cold() {
  local tag="$1"
  local ppm="${WORKDIR}/${tag}.ppm"
  if timeout 12 braunctl preview ov50e40 "$ppm" >/dev/null 2>&1 && [[ -s "$ppm" ]]; then
    analyze_ppm "$tag" "$ppm"
  else
    echo "  [${tag}] FAILED"
  fi
}

echo ""
echo "==> 2. [测试 1] 原厂严格串行上电 serial_power=1 (AVDD->4ms->DOVDD->2ms->DVDD, 5 次冷重启)"
reload_ov50 "hts_override=420 serial_power=1"
for i in 1 2 3 4 5; do
  shoot_cold "S1_cold_${i}"
  sleep 1.6
done

echo ""
echo "==> 3. [测试 2] 保持 24MHz PLL0 不断电 mclk_keep_on=1 (4 次冷断电重启)"
reload_ov50 "hts_override=420 serial_power=1 mclk_keep_on=1"
for i in 1 2 3 4; do
  shoot_cold "S2_mclkOn_${i}"
  sleep 1.6
done

echo ""
echo "==> 4. [测试 3] 电源与 MCLK 不断电，仅脉冲拉 reset_gpio (skip_rail_off=1 mclk_keep_on=1, 4 次)"
reload_ov50 "hts_override=420 skip_rail_off=1 mclk_keep_on=1"
for i in 1 2 3 4; do
  shoot_cold "S3_rstOnly_${i}"
  sleep 1.6
done

echo ""
echo "==> 5. 恢复正常待机省电模式 (serial_power=1, hts_override=0)"
reload_ov50 "serial_power=1"
sudo dmesg | grep -E "bixi OVX8000 v46a" | tail -n 5 || true
echo "==> 完成！主摄已恢复正常省电模式。"
