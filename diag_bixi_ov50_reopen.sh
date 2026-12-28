#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) 主摄 ov50e40 偶发橙红竖线 (重启好/再开又有) 现场日志与冷热重开复现脚本
set -u

echo "=== 1. 刚刚 12:28~现在 的 braun 与内核 ov50e40/camss/gt9764 日志 ==="
journalctl -u braun.service --since "10 minutes ago" --no-pager 2>&1 | tail -n 40 || true
echo "--- dmesg ov50e40 / camss / csid / csiphy / gt9764 ---"
dmesg -T | grep -iE "ov50e40|gt9764|camss|csiphy|csid|vfe|cci|bob2" | tail -n 30 || true

echo ""
echo "=== 2. 连续 6 次开流复现测试 (交替 2.0s 冷启动 与 0.1s 热重启，请保持镜头朝向正常室内光线) ==="
TMP="$(mktemp -d /tmp/bixi-reopen.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

run_shot() {
  local idx="$1"
  local tag="$2"
  local out="$TMP/s${idx}.ppm"
  if timeout 10 braunctl preview ov50e40 "$out" >/dev/null 2>&1; then
    python3 - "$idx" "$tag" "$out" <<'PY'
import sys, statistics
idx, tag, path = sys.argv[1], sys.argv[2], sys.argv[3]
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
stripes_r = sum(1 for v in hp_r if v > 8.0)
stripes_bg = sum(1 for v in hp_bg if abs(v) > 4.0)
print(f"  [#{idx} {tag:10s}] meanRGB=({sum(col_r)/w:5.1f},{sum(col_g)/w:5.1f},{sum(col_b)/w:5.1f}) maxR={max(col_r):5.1f} hpR_std={statistics.pstdev(hp_r):.2f} stripesR={stripes_r:2d} stripesBG={stripes_bg:2d}")
PY
  else
    echo "  [#$idx $tag] FAILED"
  fi
}

sleep 2.0
run_shot 1 "cold-2s"
sleep 0.1
run_shot 2 "warm-0.1s"
sleep 0.1
run_shot 3 "warm-0.1s"
sleep 2.0
run_shot 4 "cold-2s"
sleep 0.1
run_shot 5 "warm-0.1s"
sleep 2.0
run_shot 6 "cold-2s"

echo ""
echo "=== 3. 当前主摄 V4L2 实时控制值 & 亮度状态 ==="
for sd in /dev/v4l-subdev*; do
  [ -e "$sd" ] || continue
  if v4l2-ctl -d "$sd" --list-ctrls 2>/dev/null | grep -q "analogue_gain.*max=16320"; then
    echo "  ov50e40 subdev=$sd:"
    v4l2-ctl -d "$sd" --get-ctrl=exposure,analogue_gain,vertical_blanking 2>&1 | sed 's/^/    /'
    break
  fi
done
echo "--- 当前桌面自动亮度 (steinerd_v5) ---"
steinerctl status 2>&1 | grep -iE "Light|Near|Orientation" || true
for bl in /sys/class/backlight/*; do
  [ -d "$bl" ] || continue
  echo "  $(basename "$bl"): brightness=$(cat "$bl/brightness" 2>/dev/null)"
done
