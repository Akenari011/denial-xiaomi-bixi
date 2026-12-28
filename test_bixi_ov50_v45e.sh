#!/usr/bin/env bash
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
KO_NAME="ov50e40_v45e.ko"
KO_SHA="4423a946c83dc38a74f3e2686a32db1d355015137662fbe64947645b9bca034c"
WORKDIR="$(mktemp -d /tmp/bixi-ov50-v45e.XXXXXX)"
BL_PATH="/sys/class/backlight/ae94000.dsi.0/brightness"
ORIG_BL=""
if [[ -r "$BL_PATH" ]]; then
  ORIG_BL="$(cat "$BL_PATH" 2>/dev/null || true)"
fi
RFKILL_TOUCHED=0

cleanup() {
  if [[ "$RFKILL_TOUCHED" -eq 1 ]]; then
    sudo rfkill unblock all 2>/dev/null || true
  fi
  if [[ -n "$ORIG_BL" && -w "$BL_PATH" ]]; then
    echo "$ORIG_BL" | sudo tee "$BL_PATH" >/dev/null 2>&1 || true
  elif [[ -n "$ORIG_BL" && -e "$BL_PATH" ]]; then
    echo "$ORIG_BL" | sudo tee "$BL_PATH" >/dev/null 2>&1 || true
  fi
  rm -rf "$WORKDIR"
}
trap cleanup EXIT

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
  sleep 0.35
  sudo systemctl start braun.service
  sleep 1.1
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
    while idx < len(data) and data[idx] in b' \t\r\n':
        idx += 1
    if idx < len(data) and data[idx] == ord('#'):
        while idx < len(data) and data[idx] != ord('\n'):
            idx += 1
        continue
    start = idx
    while idx < len(data) and data[idx] not in b' \t\r\n':
        idx += 1
    tokens.append(data[start:idx])
idx += 1
w, h = int(tokens[1]), int(tokens[2])
pix = memoryview(data)[idx:]

col_r = [0.0] * w
col_g = [0.0] * w
col_b = [0.0] * w
step_y = 2
ny = (h + step_y - 1) // step_y
for y in range(0, h, step_y):
    row_off = y * w * 3
    for x in range(w):
        o = row_off + x * 3
        col_r[x] += pix[o]
        col_g[x] += pix[o + 1]
        col_b[x] += pix[o + 2]
for x in range(w):
    col_r[x] /= ny
    col_g[x] /= ny
    col_b[x] /= ny

rg = [col_r[x] - col_g[x] for x in range(w)]
bg = [col_b[x] - col_g[x] for x in range(w)]

def highpass(arr, rad=4):
    n = len(arr)
    out = [0.0] * n
    for i in range(n):
        lo = max(0, i - rad)
        hi = min(n, i + rad + 1)
        out[i] = arr[i] - sum(arr[lo:hi]) / (hi - lo)
    return out

hp_rg = highpass(rg)
hp_bg = highpass(bg)
std_rg = statistics.pstdev(hp_rg)
std_bg = statistics.pstdev(hp_bg)
st_r = sum(1 for v in hp_rg if v > 4.0)
st_b = sum(1 for v in hp_bg if v > 4.0)

def top_dft(arr):
    n = len(arr)
    best_mag, best_k = 0.0, 0
    for k in range(15, 100):
        re = 0.0
        im = 0.0
        ang = -2.0 * math.pi * k / n
        for x in range(n):
            a = ang * x
            re += arr[x] * math.cos(a)
            im += arr[x] * math.sin(a)
        mag = math.hypot(re, im) / n
        if mag > best_mag:
            best_mag, best_k = mag, k
    T = (n / best_k) if best_k else 0.0
    return best_mag, best_k, T

mag_r, kr, tr = top_dft(hp_rg)
mag_b, kb, tb = top_dft(hp_bg)
mr, mg, mb = sum(col_r)/w, sum(col_g)/w, sum(col_b)/w
print(f"  [{tag:18s}] RGB=({mr:5.1f},{mg:5.1f},{mb:5.1f}) hpR={std_rg:4.2f} hpB={std_bg:4.2f} stR={st_r:2d} stB={st_b:2d} | DFT_R={mag_r:.2f}(k={kr},T={tr:.2f}) DFT_B={mag_b:.2f}(k={kb},T={tb:.2f})")
PY
}

shoot_one() {
  local tag="$1"
  local ppm="${WORKDIR}/${tag}.ppm"
  local out
  if out="$(timeout 12 braunctl preview ov50e40 "$ppm" 2>&1)"; then
    if [[ -s "$ppm" ]]; then
      analyze_ppm "$tag" "$ppm"
      return 0
    fi
  fi
  echo "  [${tag}] NO_FRAME: $(echo "$out" | tail -n 2 | tr '\n' ' ')"
  return 1
}

echo ""
echo "==> 2. [实验 A] 数学区分 传感器内部 PLL2 vs 外部 2343.75 Hz"
reload_ov50 "force_24m=1 hts_override=420"
shoot_one "A1_hts420_base" || true

reload_ov50 "force_24m=1 hts_override=420 pll2_override=420"
shoot_one "A2_hts420_p420_1" || true
sleep 0.3
shoot_one "A2_hts420_p420_2" || true

reload_ov50 "force_24m=1 pll2_override=420"
shoot_one "A3_hts400_p420_1" || true
sleep 0.3
shoot_one "A3_hts400_p420_2" || true

echo ""
echo "==> 3. [实验 B] 灵敏探测器 (HTS=420) 下逐一隔离外设：屏幕亮度 & Wi-Fi/蓝牙"
reload_ov50 "force_24m=1 hts_override=420"

if [[ -n "$ORIG_BL" ]]; then
  echo "  (原内屏亮度=${ORIG_BL}，先测极暗=10，再测极亮=16000，测完立刻恢复)"
  echo 10 | sudo tee "$BL_PATH" >/dev/null 2>&1 || true
  sleep 0.3
  shoot_one "B1_bl10" || true
  echo 16000 | sudo tee "$BL_PATH" >/dev/null 2>&1 || true
  sleep 0.3
  shoot_one "B1_bl16000" || true
  echo "$ORIG_BL" | sudo tee "$BL_PATH" >/dev/null 2>&1 || true
fi

echo "  (临时关闭 Wi-Fi/蓝牙 3 秒排查 WCN7860 / vreg_s7i_1p2 共载，测完立即恢复)"
RFKILL_TOUCHED=1
sudo rfkill block all 2>/dev/null || true
sleep 1.2
shoot_one "B2_rfkill_1" || true
shoot_one "B2_rfkill_2" || true
sudo rfkill unblock all 2>/dev/null || true
RFKILL_TOUCHED=0

echo ""
echo "==> 4. 当前电源/充电状态 + 恢复主摄默认模式"
for ps in /sys/class/power_supply/*; do
  if [[ -r "$ps/status" ]]; then
    st="$(cat "$ps/status" 2>/dev/null || true)"
    cur="$(cat "$ps/current_now" 2>/dev/null || echo -)"
    onl="$(cat "$ps/online" 2>/dev/null || echo -)"
    echo "  $(basename "$ps"): status=${st} online=${onl} current_now=${cur}"
  fi
done
reload_ov50 "force_24m=1"
sudo dmesg | grep -E "stream on v45e" | tail -n 8 || true
echo "==> 完成！亮度、Wi-Fi/蓝牙与主摄均已恢复正常。"
