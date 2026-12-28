#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.3 全方位一键验收脚本 (只读，不修改系统)
set -u

echo "=== 0. v4.3 专项：200ms 展开零花屏 / OVX8000 原厂校准 / MDSS 三路块复位 / 自动亮度 ==="
uname -a
if [ -r /proc/device-tree/soc@0/display-subsystem@ae00000/resets ]; then
  echo "DT mdss resets bytes = $(wc -c < /proc/device-tree/soc@0/display-subsystem@ae00000/resets) (期望 24)"
fi
dmesg | grep -E "bixi OVX8000|enable seq=|bl delayed seq=|early MDSS block resets" | tail -n 20 || true
echo "  cmd_dma_timeout=$(dmesg | grep -c 'cmd dma timeout' || true) panel_init_fail=$(dmesg | grep -c 'failed to initialise panel' || true) frame_done_to=$(dmesg | grep -c 'frame done timeout' || true) smmu_fault=$(dmesg | grep -ciE 'arm-smmu.*(Unhandled context fault|context fault)' || true)"

echo "=== 1. 自动亮度 steinerd_v4 实时读数 ==="
echo "  steinerd=$(systemctl is-active steinerd.service 2>/dev/null) sha256=$(sha256sum /usr/bin/steinerd 2>/dev/null | awk '{print substr($1,1,12)}')"
if command -v busctl >/dev/null 2>&1; then
  echo "  LightLevel=$(busctl get-property net.hadess.SensorProxy /net/hadess/SensorProxy net.hadess.SensorProxy LightLevel 2>/dev/null || echo N/A)"
fi
journalctl -u steinerd.service -b --no-pager -n 10 | grep -iE "light|lid|sensor core" || true

echo "=== 2. 三摄识别与主摄原厂校准状态 ==="
braunctl list 2>&1 || true

echo "=== 3. 基础外设 / VoLTE / 显示ICC / 马达 / 电池 ==="
ip -br link show wlan0 2>/dev/null || true
cat /proc/asound/cards 2>/dev/null || true
echo "  hapticd=$(systemctl is-active hapticd.service 2>/dev/null) lra_period_us=$(cat /sys/module/qcom_spmi_haptics/parameters/lra_period_us 2>/dev/null || echo N/A)"
for p in /sys/class/power_supply/bq27z561-{0,1}; do
  [ -d "$p" ] || continue
  echo "  $(basename "$p"): cap=$(cat "$p/capacity")% volt=$(cat "$p/voltage_now")uV cur=$(cat "$p/current_now")uA status=$(cat "$p/status")"
done
