#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4 全方位一键验收脚本 (只读，不修改系统)
set -u

echo "=== 1. 内核 / cmdline / WiFi / 声卡 / 核心服务 ==="
uname -a
cat /proc/cmdline
ip -br link show wlan0 2>/dev/null || true
cat /proc/asound/cards 2>/dev/null || true
systemctl is-active steinerd.service gf3626-qtee-resident.service dmail.service 2>/dev/null | paste -sd ' ' -

echo "=== 2. VoLTE 音频链路 (确认 PCM 12=VA LPI, PCM 13=Voice Policy, 14/15=Voice BE) ==="
aplay -l 2>/dev/null | grep -E "card 0:|device " || true
arecord -l 2>/dev/null | grep -E "card 0:|device " || true
echo "--- 关键 VoLTE 混音控件 ---"
amixer -c 0 controls 2>/dev/null | grep -iE "Voice Call|VA_AIF1 Capture" || true
echo "--- UCM2 Verbs ---"
alsaucm -c Xiaomi-MIX-Flip-2 list _verbs 2>&1 || true
echo "--- voice.bin 存在性 ---"
ls -la /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin /usr/lib/modules/"$(uname -r)"/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin 2>/dev/null || true
dmesg | grep -iE "voice profile|q6apm|sc8280xp|lpass-va-macro|cs35l43" | tail -n 15 || true

echo "=== 3. 显示 90Hz / EDID / 单机出厂 ICC 色准状态 ==="
for d in /sys/class/drm/card*-DSI-*; do
  [ -d "$d" ] || continue
  echo "--- $(basename "$d") ---"
  echo "  status=$(cat "$d/status" 2>/dev/null) edid_bytes=$(wc -c < "$d/edid" 2>/dev/null || echo 0)"
  sed 's/^/  mode: /' "$d/modes" 2>/dev/null || true
done
if command -v denialctl >/dev/null 2>&1 && [ -S /run/user/1000/denial/control.sock ]; then
  echo "--- denialctl color ---"
  sudo -u a XDG_RUNTIME_DIR=/run/user/1000 denialctl color 2>&1 || true
  echo "--- denialctl color icc ---"
  sudo -u a XDG_RUNTIME_DIR=/run/user/1000 denialctl color icc 2>&1 || true
fi

echo "=== 4. 电池满充 / CPU / UFS / THP / steinerd 状态 ==="
echo "sched_util_clamp_min_rt_default=$(cat /proc/sys/kernel/sched_util_clamp_min_rt_default 2>/dev/null || echo N/A)"
echo "UFS auto_hibern8=$(cat /sys/devices/platform/soc@0/*ufs*/auto_hibern8 2>/dev/null | head -n1 || echo N/A)"
echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo N/A)"
for p in /sys/class/power_supply/bq27z561-{0,1}; do
  [ -d "$p" ] || continue
  echo "$(basename "$p"): cap=$(cat "$p/capacity")% volt=$(cat "$p/voltage_now")uV cur=$(cat "$p/current_now")uA temp=$(cat "$p/temp") status=$(cat "$p/status")"
done
journalctl -u steinerd.service -b --no-pager -n 10 | grep -iE "light|lid|sensor core" || true

echo "=== 5. 三摄识别与原厂调优状态 ==="
braunctl list 2>&1 || true
