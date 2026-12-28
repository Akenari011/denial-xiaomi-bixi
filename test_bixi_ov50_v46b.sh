#!/usr/bin/env bash
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
KO_NAME="ov50e40_v46b.ko"
KO_SHA="ccc4864082ce9bfb146c2510bfe8daa8b58219a951309c18680c5b3b866070ae"
WORKDIR="$(mktemp -d /tmp/bixi-ov50-v46b.XXXXXX)"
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

STRIPE_HITS=0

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
    STRIPE_HITS=$((STRIPE_HITS + 1))
  fi
}

shoot_cold() {
  local tag="$1"
  local ppm="${WORKDIR}/${tag}.ppm"
  if timeout 12 braunctl preview ov50e40 "$ppm" >/dev/null 2>&1 && [[ -s "$ppm" ]]; then
    analyze_ppm "$tag" "$ppm"
  else
    echo "  [${tag}] FAILED"
    STRIPE_HITS=$((STRIPE_HITS + 1))
  fi
}

echo ""
echo "==> 2. [验证 A] MCLK先行(2ms) + 原厂串行上电 + 正常彻底断电断时钟 (mclk_first=1 serial_power=1, 6 次冷重启)"
reload_ov50 "hts_override=420 serial_power=1 mclk_first=1"
STRIPE_HITS=0
for i in 1 2 3 4 5 6; do
  shoot_cold "A_mf1_cold_${i}"
  sleep 1.6
done

if [[ "$STRIPE_HITS" -eq 0 ]]; then
  echo ""
  echo "🎉🎉 [验证 A 6/6 全绿 0 条纹!] 彻底根治！(0 待机耗电，正常彻底断电断时钟!)"
else
  echo ""
  echo "==> 3. [验证 B] 检查重装 mclk_keep_on=1 3 次 (区分 MCLK 时序 vs PLL0 每次启动随机态)"
  for r in 1 2 3; do
    reload_ov50 "hts_override=420 serial_power=1 mclk_keep_on=1"
    shoot_cold "B_mk_rel${r}_1"
    sleep 1.6
    shoot_cold "B_mk_rel${r}_2"
  done
fi

echo ""
echo "==> 4. 恢复正常模式 (mclk_first=1 serial_power=1 hts_override=0)"
reload_ov50 "serial_power=1 mclk_first=1"
sudo dmesg | grep -E "bixi OVX8000 v46b" | tail -n 5 || true
echo "==> 完成！主摄可直接正常打开拍照。"
