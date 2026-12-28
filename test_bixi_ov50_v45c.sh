#!/usr/bin/env bash
set -euo pipefail

RAW_BASE="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
KO_NAME="ov50e40_v45c.ko"
KO_SHA="5028fa5c215bc6b039b0068ca9751d712659bd516c285a0dc378f31c7707e292"
WORKDIR="$(mktemp -d /tmp/bixi-ov50-v45c.XXXXXX)"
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
  sleep 0.4
  sudo systemctl start braun.service
  sleep 1.2
}

analyze_ppm() {
  local tag="$1"
  local ppm="$2"
  python3 - "$tag" "$ppm" <<'PY'
import sys, math, statistics

tag, path = sys.argv[1], sys.argv[2]
try:
    with open(path, 'rb') as f:
        data = f.read()
except Exception as e:
    print(f"  [{tag:18s}] READ_ERR: {e}")
    sys.exit(0)

# Parse P6 header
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
if len(tokens) < 4 or tokens[0] != b'P6':
    print(f"  [{tag:18s}] BAD_PPM")
    sys.exit(0)
w, h = int(tokens[1]), int(tokens[2])
pix = memoryview(data)[idx:]
if len(pix) < w * h * 3:
    print(f"  [{tag:18s}] TRUNC_PPM")
    sys.exit(0)

# Column-wise means (since preview is 768x1024 rotated 90 deg, columns = sensor rows / 4)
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
stripes_r = sum(1 for v in hp_rg if v > 4.0)
stripes_b = sum(1 for v in hp_bg if v > 4.0)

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
print(f"  [{tag:18s}] RGB=({mr:5.1f},{mg:5.1f},{mb:5.1f}) hpR={std_rg:4.2f} stR={stripes_r:2d} stB={stripes_b:2d} | DFT_R={mag_r:.2f}(k={kr},T={tr:.2f}px) DFT_B={mag_b:.2f}(k={kb},T={tb:.2f}px)")
PY
}

shoot_one() {
  local tag="$1"
  local ppm="${WORKDIR}/${tag}.ppm"
  local out
  if out="$(timeout 12 braunctl -d ov50e40 -p "$ppm" 2>&1)"; then
    if [[ -s "$ppm" ]]; then
      analyze_ppm "$tag" "$ppm"
      return 0
    fi
  fi
  echo "  [${tag}] NO_FRAME: $(echo "$out" | tail -n 2 | tr '\n' ' ')"
  return 1
}

BEST_MODE="force_24m=1"
MODE19_OK=0

echo ""
echo "==> 2. [实验 1] 解锁原厂 19.2 MHz BI_TCXO (force_480m_phy=1 stock_stream_on=0)"
reload_ov50 "force_480m_phy=1 stock_stream_on=0"
if shoot_one "E1a_19m_f480_1"; then
  MODE19_OK=1
else
  echo "  [尝试 1b] 19.2 MHz + force_480m_phy=1 + stock_stream_on=0 + reg4800=100(0x64)"
  reload_ov50 "force_480m_phy=1 stock_stream_on=0 reg4800=100"
  if shoot_one "E1b_19m_480_64_1"; then
    MODE19_OK=2
  fi
fi

if [[ "$MODE19_OK" -gt 0 ]]; then
  echo "  [19.2 MHz 出图成功!] 追加 3 次冷/热开流连测："
  sleep 0.2
  shoot_one "E1_19m_warm_2" || true
  sleep 2.0
  shoot_one "E1_19m_cold_3" || true
  sleep 0.2
  shoot_one "E1_19m_warm_4" || true
  if [[ "$MODE19_OK" -eq 1 ]]; then
    BEST_MODE="force_480m_phy=1 stock_stream_on=0"
  else
    BEST_MODE="force_480m_phy=1 stock_stream_on=0 reg4800=100"
  fi
fi
sudo dmesg | grep -E "ov50e40|csiphy" | tail -n 6 || true

echo ""
echo "==> 3. [实验 2] 24 MHz + HTS=420 (+5% 行周期，数学判定内/外部条纹源)"
reload_ov50 "force_24m=1 hts_override=420"
shoot_one "E2_24m_hts420_1" || true
sleep 2.0
shoot_one "E2_24m_hts420_2" || true

echo ""
echo "==> 4. [实验 3] 24 MHz + group_hold=0 (排除 Group-0 Hold 影响)"
reload_ov50 "force_24m=1 group_hold=0"
shoot_one "E3_24m_nogh_1" || true
sleep 2.0
shoot_one "E3_24m_nogh_2" || true

echo ""
echo "==> 5. 电源轨 (s7i / l1i / bob2) 与 CSIPHY 时钟汇总 + 恢复最佳可用模式 (${BEST_MODE})"
reload_ov50 "${BEST_MODE}"
for r in /sys/class/regulator/regulator.*; do
  rn="$(cat "$r/name" 2>/dev/null || true)"
  case "$rn" in
    *s7i*|*l1i*|*l10b*|*bob2*|*wide_avdd*|*l7m*)
      st="$(cat "$r/state" 2>/dev/null || echo -)"
      uv="$(cat "$r/microvolts" 2>/dev/null || echo -)"
      md="$(cat "$r/mode" 2>/dev/null || echo -)"
      echo "  ${rn}: state=${st} uV=${uv} mode=${md}"
      ;;
  esac
done
sudo grep -E "cam_cc_csiphy1_clk|cam_bist_mclk_cc_mclk1" /sys/kernel/debug/clk/clk_summary 2>/dev/null | head -n 6 || true
sudo dmesg | grep -E "ov50e40.*v45c" | tail -n 6 || true
echo "==> 完成！当前主摄运行在 ${BEST_MODE}，可直接正常拍照。"
