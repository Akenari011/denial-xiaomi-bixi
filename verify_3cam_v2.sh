#!/usr/bin/env bash
set -euo pipefail

echo "=== 1. 内核 / cmdline / CMA / 基础外设 ==="
uname -a
cat /proc/cmdline
grep -i cma /proc/meminfo || true
ip -br link show wlan0 2>/dev/null || echo "wlan0: missing"
cat /proc/asound/cards 2>/dev/null || echo "no soundcards"

echo "=== 2. 三摄与马达内核探针日志 ==="
dmesg | grep -iE 'camss|csiphy|ov32b40|s5kjn5|ov50e40|gt9764|pm8010|camera_wide|gpi 800000' | tail -n 40 || true

echo "=== 3. braunctl 识别的三颗摄像头与自动对焦状态 ==="
braunctl list 2>&1 || true

echo "=== 4. 逐颗实拍三摄样张 (带 25 秒超时保护) ==="
mkdir -p /home/a/Pictures
for cam in ov50e40 s5kjn5 ov32b40; do
  out="/home/a/Pictures/bixi_v2_${cam}.jpg"
  rm -f "$out"
  echo "--- 试拍 $cam -> $out ---"
  if timeout -k 2 25 braunctl shot "$cam" "$out" 2>&1; then
    chown a:a "$out" 2>/dev/null || true
    ls -lh "$out"
    file "$out" 2>/dev/null || true
  else
    echo "  [拍摄跳过或失败 exit=$?]"
  fi
done

echo "=== 5. 拍完后再看一次 CAMSS/CSIPHY 尾部日志 ==="
dmesg | grep -iE 'camss|csiphy|ov50e40|s5kjn5|ov32b40|gt9764|timeout|error|fail' | tail -n 20 || true
