#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.2 综合只读诊断脚本：
# 1) 验证 v4.2 MDSS 三路复位 / SMMU / 无花屏 / 内屏 dcs0a 状态
# 2) 采集主摄 ov50e40 / camss 内核日志，核查 48 条青紫竖线闪烁是否伴随 CSIPHY/CSID 报错
# 3) 实测前/后 TCS3720 原始通道读数，并在开启/关闭 proximity 时做对照，100% 实锤亮度突涨与遮外屏变暗原因
set -u

echo "=== 1. v4.2 内核与 MDSS/SMMU/面板状态 ==="
uname -a
if [ -r /proc/device-tree/soc@0/display-subsystem@ae00000/resets ]; then
  echo "DT mdss resets bytes = $(wc -c < /proc/device-tree/soc@0/display-subsystem@ae00000/resets) (期望 24)"
fi
dmesg | grep -E "early MDSS block resets|MDSS post-reset power cycle done|prepare done seq=|enable seq=|bl delayed seq=|dcs0a panel=" | tail -n 18 || true
echo "  cmd_dma_timeout=$(dmesg | grep -c 'cmd dma timeout' || true) panel_init_fail=$(dmesg | grep -c 'failed to initialise panel' || true) frame_done_to=$(dmesg | grep -c 'frame done timeout' || true) smmu_fault=$(dmesg | grep -ciE 'arm-smmu.*context fault' || true)"

echo "=== 2. 主摄 OVX8000 (ov50e40) 与 CAMSS / CSID / CSIPHY 日志 ==="
dmesg | grep -iE "ov50e40|gt9764|camss|csid|csiphy|vfe|cci|1-003d|7-0010|overflow|crc|ecc|sof" | tail -n 35 || true
echo "--- 当前 braun 主摄配置 ---"
ls -la /etc/braun/ov50e40.toml /usr/share/braun/sensors/ov50e40.toml 2>/dev/null || true
head -n 12 /usr/share/braun/sensors/ov50e40.toml 2>/dev/null || true

echo "=== 3. 当前屏幕亮度与自动亮度 / 光感传感器对照实测 ==="
for bl in /sys/class/backlight/*; do
  [ -d "$bl" ] || continue
  echo "$(basename "$bl"): brightness=$(cat "$bl/brightness" 2>/dev/null) actual=$(cat "$bl/actual_brightness" 2>/dev/null) max=$(cat "$bl/max_brightness" 2>/dev/null)"
done
echo "--- steinerctl status (初始) ---"
steinerctl status 2>&1 | grep -iE "Light|Near|Orientation|Lid" || true

BACK_SUID="$(steinerctl list-all 2>/dev/null | grep -i "Back Ambient Light Strm" | head -n1 | awk '{print $2}')"
echo "BACK_SUID=${BACK_SUID:-none}"

echo "--- [A] 常规态 (未开 proximity): front ambient_light_raw (2.5s) ---"
timeout 2.5 steinerctl raw ambient_light_raw 2>&1 | head -n 12 || true
echo "--- [A] 常规态: front ambient_light (厂商融合, 2.5s) ---"
timeout 2.5 steinerctl raw ambient_light 2>&1 | head -n 8 || true
if [ -n "${BACK_SUID:-}" ]; then
  echo "--- [A] 常规态: back light strm (2.5s) ---"
  timeout 2.5 steinerctl raw-uid "$BACK_SUID" 2>&1 | head -n 10 || true
fi

echo "--- [B] 模拟打开传感器 App (同时订阅 proximity + light): 采集 3s ---"
timeout 3.5 steinerctl watch proximity >/dev/null 2>&1 &
WPID=$!
sleep 0.5
echo "  [开启 proximity 后 front ambient_light_raw]"
timeout 2.5 steinerctl raw ambient_light_raw 2>&1 | head -n 12 || true
echo "  [开启 proximity 后 steinerctl status]"
steinerctl status 2>&1 | grep -iE "Light|Near" || true
for bl in /sys/class/backlight/*; do
  [ -d "$bl" ] || continue
  echo "  after $(basename "$bl"): brightness=$(cat "$bl/brightness" 2>/dev/null)"
done
wait "$WPID" 2>/dev/null || true

echo "--- deniald 自动亮度配置片段 ---"
grep -iE "auto|bright|light" /home/a/.config/denial/settings.json 2>/dev/null | head -n 20 || true
echo "=== 诊断采集完成 ==="
