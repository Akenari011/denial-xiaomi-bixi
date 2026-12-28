#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) 主摄 ov50e40 偶发 80 行橙红竖线 15 秒精准 A/B 隔离定位脚本
# 依次隔离：
#   A) 解绑主摄马达 gt9764 7-000c (彻底断电 VAF vreg_l7m_3p104) 连续拍 4 次 + 实时读开流供电轨
#   B) 恢复马达 7-000c，强制固定 dcg_mode=1 (HCG) / dcg_mode=0 (LCG) 各拍 2 次
#   C) 测试 reg4012=0x84 (原厂冷启动 BLC) 拍 2 次
# 结束时自动 100% 恢复原状态。
set -u

TMP="$(mktemp -d /tmp/bixi-ov50-ab.XXXXXX)"
VCM_UNBOUND=0
cleanup() {
  if [ "$VCM_UNBOUND" -eq 1 ] && [ -w /sys/bus/i2c/drivers/gt9764/bind ]; then
    systemctl stop braun.service 2>/dev/null || true
    echo "7-000c" > /sys/bus/i2c/drivers/gt9764/bind 2>/dev/null || true
    sleep 0.3
    systemctl start braun.service 2>/dev/null || true
  fi
  if [ -d /sys/module/ov50e40/parameters ]; then
    echo -1 > /sys/module/ov50e40/parameters/dcg_mode 2>/dev/null || true
    echo 140 > /sys/module/ov50e40/parameters/reg4012 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

shot_stat() {
  local label="$1"
  local out="$TMP/${label}.ppm"
  if timeout 10 braunctl preview ov50e40 "$out" >/dev/null 2>&1; then
    python3 - "$label" "$out" <<'PY'
import sys, statistics
label, path = sys.argv[1], sys.argv[2]
with open(path, "rb") as f:
    f.readline()
    line = f.readline()
    while line.startswith(b"#"): line = f.readline()
    w, h = map(int, line.split())
    f.readline()
    raw = f.read()
stride = w * 3
col_r, col_g, col_b = [0.0]*w, [0.0]*w, [0.0]*w
for y in range(0, h, 4):
    row = raw[y*stride:(y+1)*stride]
    for x in range(w):
        i = x*3
        col_r[x] += row[i]; col_g[x] += row[i+1]; col_b[x] += row[i+2]
n = len(range(0, h, 4))
col_r = [v/n for v in col_r]; col_g = [v/n for v in col_g]; col_b = [v/n for v in col_b]
hp_r = [col_r[x] - sum(col_r[max(0,x-5):min(w,x+6)])/len(col_r[max(0,x-5):min(w,x+6)]) for x in range(w)]
bg = [col_b[x] - col_g[x] for x in range(w)]
hp_bg = [bg[x] - sum(bg[max(0,x-5):min(w,x+6)])/len(bg[max(0,x-5):min(w,x+6)]) for x in range(w)]
sr = sum(1 for v in hp_r if v > 8.0)
sbg = sum(1 for v in hp_bg if abs(v) > 4.0)
print(f"  [{label:16s}] meanRGB=({sum(col_r)/w:5.1f},{sum(col_g)/w:5.1f},{sum(col_b)/w:5.1f}) maxR={max(col_r):5.1f} hpR_std={statistics.pstdev(hp_r):.2f} stripesR={sr:2d} stripesBG={sbg:2d}")
PY
  else
    echo "  [$label] FAILED"
  fi
}

dump_regs_live() {
  for r in /sys/class/regulator/regulator.*; do
    [ -r "$r/name" ] || continue
    rn="$(cat "$r/name" 2>/dev/null || true)"
    case "$rn" in
      *bob2*|*wide_avdd*|*l1i*|*l7m*|*l10b*)
        echo "    $rn: state=$(cat "$r/state" 2>/dev/null) uV=$(cat "$r/microvolts" 2>/dev/null) mode=$(cat "$r/mode" 2>/dev/null || echo -)"
        ;;
    esac
  done
}

echo "=== [实验 A] 解绑主摄马达 7-000c (彻底断电 VAF)，连拍 4 次 + 抓开流时电源轨 ==="
systemctl stop braun.service 2>/dev/null || true
sleep 0.2
if [ -e /sys/bus/i2c/drivers/gt9764/7-000c ]; then
  echo "7-000c" > /sys/bus/i2c/drivers/gt9764/unbind
  VCM_UNBOUND=1
fi
sleep 0.3
systemctl start braun.service 2>/dev/null || true
sleep 0.8

(
  sleep 1.2
  echo "  --- 开流期间电源轨实时状态 (无马达) ---"
  dump_regs_live
) &
BG_PID=$!
shot_stat "A1_noVCM_cold"
wait "$BG_PID" 2>/dev/null || true
sleep 0.1
shot_stat "A2_noVCM_warm"
sleep 1.5
shot_stat "A3_noVCM_cold"
sleep 0.1
shot_stat "A4_noVCM_warm"

echo ""
echo "=== [实验 B] 恢复主摄马达 7-000c，测试固定 HCG (dcg_mode=1) 与 LCG (dcg_mode=0) ==="
systemctl stop braun.service 2>/dev/null || true
sleep 0.2
if [ "$VCM_UNBOUND" -eq 1 ]; then
  echo "7-000c" > /sys/bus/i2c/drivers/gt9764/bind 2>/dev/null || true
  VCM_UNBOUND=0
fi
sleep 0.3
systemctl start braun.service 2>/dev/null || true
sleep 0.8

echo 1 > /sys/module/ov50e40/parameters/dcg_mode
sleep 1.5
shot_stat "B1_HCG_cold"
sleep 0.1
shot_stat "B2_HCG_warm"

echo 0 > /sys/module/ov50e40/parameters/dcg_mode
sleep 1.5
shot_stat "B3_LCG_cold"
sleep 0.1
shot_stat "B4_LCG_warm"

echo ""
echo "=== [实验 C] 恢复 dcg_mode=-1，测试 reg4012=0x84 (132) 原厂冷 BLC ==="
echo -1 > /sys/module/ov50e40/parameters/dcg_mode
echo 132 > /sys/module/ov50e40/parameters/reg4012
sleep 1.5
shot_stat "C1_4012x84_cold"
sleep 0.1
shot_stat "C2_4012x84_warm"
echo 140 > /sys/module/ov50e40/parameters/reg4012

echo ""
echo "=== 当前控制值与电源轨 (已全部恢复默认) ==="
for sd in /dev/v4l-subdev*; do
  [ -e "$sd" ] || continue
  if v4l2-ctl -d "$sd" --list-ctrls 2>/dev/null | grep -q "analogue_gain.*max=16320"; then
    v4l2-ctl -d "$sd" --get-ctrl=exposure,analogue_gain,vertical_blanking 2>&1 | sed 's/^/  /'
    break
  fi
done
