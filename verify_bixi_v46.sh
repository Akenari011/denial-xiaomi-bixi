#!/usr/bin/env bash
set -euo pipefail

WORKDIR="$(mktemp -d /tmp/bixi-verify-v46.XXXXXX)"
RFKILL_TOUCHED=0
cleanup() {
  if [[ "$RFKILL_TOUCHED" -eq 1 ]]; then
    sudo rfkill unblock all 2>/dev/null || true
  fi
  if [[ -w /sys/module/ov50e40/parameters/hts_override ]]; then
    echo 0 | sudo tee /sys/module/ov50e40/parameters/hts_override >/dev/null 2>&1 || true
  elif [[ -e /sys/module/ov50e40/parameters/hts_override ]]; then
    echo 0 | sudo tee /sys/module/ov50e40/parameters/hts_override >/dev/null 2>&1 || true
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

echo "=== 1. v4.6 内核、电源轨 (s7i HPM / bob2 HPM)、主摄与面板日志 ==="
uname -a
sudo dmesg | grep -E "bixi OVX8000|gt9764 silent-ramp|vreg_bob2|vreg_s7i|panel-xiaomi-bixi.*(prepare done|enable seq|bl delayed|dcs0a)" | tail -n 16 || true
for r in /sys/class/regulator/regulator.*; do
  rn="$(cat "$r/name" 2>/dev/null || true)"
  case "$rn" in
    *s7i*|*l1i*|*bob2*|*wide_avdd*)
      st="$(cat "$r/state" 2>/dev/null || echo -)"
      uv="$(cat "$r/microvolts" 2>/dev/null || echo -)"
      echo "  ${rn}: state=${st} uV=${uv}"
      ;;
  esac
done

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
print(f"  [{tag:18s}] hpR={sr:4.2f} hpB={sb:4.2f} stR={st_r:2d} stB={st_b:2d} | DFT_R={mr:.2f}(k={kr}) DFT_B={mb:.2f}(k={kb})")
PY
}

shoot() {
  local tag="$1"
  local ppm="${WORKDIR}/${tag}.ppm"
  if timeout 12 braunctl preview ov50e40 "$ppm" >/dev/null 2>&1 && [[ -s "$ppm" ]]; then
    analyze_ppm "$tag" "$ppm"
  else
    echo "  [${tag}] FAILED"
  fi
}

echo ""
echo "=== 2. 主摄默认模式 (HTS=400) + 地狱压力 (HTS=420 + 断 Wi-Fi/BT rfkill) 验收 ==="
shoot "V46_def_1"
shoot "V46_def_2"
echo 420 | sudo tee /sys/module/ov50e40/parameters/hts_override >/dev/null
shoot "V46_hts420_wifiON"
RFKILL_TOUCHED=1
sudo rfkill block all 2>/dev/null || true
sleep 1.2
shoot "V46_hts420_rfkill1"
shoot "V46_hts420_rfkill2"
sudo rfkill unblock all 2>/dev/null || true
RFKILL_TOUCHED=0
echo 0 | sudo tee /sys/module/ov50e40/parameters/hts_override >/dev/null

echo ""
echo "=== 3. 基础外设 (Wi-Fi / 声卡 / 指纹 / 光感 steinerd_v5) 状态 ==="
systemctl is-active steinerd.service braun.service dmail.service 2>/dev/null | tr '\n' ' '; echo ""
aplay -l 2>/dev/null | grep -E "card 0" || true
busctl get-property io.denial.Sensors /io/denial/Sensors io.denial.Sensors Light 2>/dev/null || true
echo "==> v4.6 验收完成！"
