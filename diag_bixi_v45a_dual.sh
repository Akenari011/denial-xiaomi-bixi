#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.5a 主摄 no-frame 与展开平放最低亮度 双合一只读诊断脚本 (约 6 秒)
set -u

echo "=== 1. 内核版本、主摄 DT/时钟/电源轨与 CAMSS/OV50E40/GT9764 日志 ==="
uname -a
dmesg | grep -iE "ov50e40|gt9764|camss|csiphy|csid|vfe|cci|bob2|19200000|1348800000|7-0010|7-000c|1-000c|panel-xiaomi-bixi.*enable seq=|bl delayed" | tail -n 45 || true

echo "--- 电源轨实时状态 (vreg_bob2 / avdd / dvdd / vaf) ---"
for r in /sys/class/regulator/regulator.*; do
  [ -r "$r/name" ] || continue
  rn="$(cat "$r/name" 2>/dev/null || true)"
  case "$rn" in
    *bob2*|*wide_avdd*|*l1i*|*l7m*|*l10b*)
      echo "  $rn: state=$(cat "$r/state" 2>/dev/null || echo ?) uV=$(cat "$r/microvolts" 2>/dev/null || echo ?) mode=$(cat "$r/mode" 2>/dev/null || echo -)"
      ;;
  esac
done

if [ -r /sys/kernel/debug/clk/clk_summary ]; then
  echo "--- MCLK / CSIPHY 时钟 ---"
  grep -iE "mclk2|csiphy1" /sys/kernel/debug/clk/clk_summary | head -n 10 || true
fi

echo "--- braunctl list & braun.service 日志 ---"
timeout 6 braunctl list 2>&1 || true
journalctl -u braun.service -n 30 --no-pager 2>&1 || true

echo ""
echo "=== 2. 展开平放桌上：自动亮度、折叠态与前后光感实时原始值 ==="
sha256sum /usr/bin/steinerd 2>/dev/null || true
for bl in /sys/class/backlight/*; do
  [ -d "$bl" ] || continue
  echo "  $(basename "$bl"): brightness=$(cat "$bl/brightness" 2>/dev/null) actual=$(cat "$bl/actual_brightness" 2>/dev/null) max=$(cat "$bl/max_brightness" 2>/dev/null)"
done

echo "--- steinerctl status ---"
steinerctl status 2>&1 || true

echo "--- 前光感 ambient_light_raw (2s) ---"
timeout 2 steinerctl raw ambient_light_raw 2>&1 | head -n 8 || true
echo "--- 前光感 ambient_light (厂商融合, 2s) ---"
timeout 2 steinerctl raw ambient_light 2>&1 | head -n 6 || true

BACK_SUID="$(steinerctl list-all 2>/dev/null | grep -i "Back Ambient Light Strm" | head -n1 | awk '{print $2}')"
echo "--- 后光感 Back Ambient Light Strm (SUID=${BACK_SUID:-none}, 2s) ---"
if [ -n "${BACK_SUID:-}" ]; then
  timeout 2 steinerctl raw-uid "$BACK_SUID" 2>&1 | head -n 8 || true
fi

echo "--- 铰链 / 折叠态读数 (1.5s) ---"
timeout 1.5 steinerctl raw hinge_angle 2>&1 | head -n 4 || true
timeout 1.5 steinerctl raw flip_status 2>&1 | head -n 4 || true
echo "--- SW_LID / gpio / hall 状态 ---"
grep -iE "lid|hall|fold" /sys/class/input/event*/device/name 2>/dev/null || true
for sw in /sys/class/switch/*/state /sys/class/extcon/*/state; do
  [ -r "$sw" ] && echo "  $sw = $(cat "$sw" 2>/dev/null)" || true
done
echo "=== 诊断完成 ==="
