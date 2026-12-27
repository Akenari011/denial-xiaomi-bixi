#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v3 终极融合包一键全项验收脚本
set -u

echo "=== 1. 内核 / 启动参数 / 关键外设 (WiFi / 声卡 / 指纹 / 背光曲线) ==="
uname -a
cat /proc/cmdline
ip -br link show wlan0 2>/dev/null || echo "wlan0 missing"
cat /proc/asound/cards 2>/dev/null || true
echo "services: steinerd=$(systemctl is-active steinerd.service) gf3626=$(systemctl is-active gf3626-qtee-resident.service) fprintd=$(systemctl is-active fprintd.service || true)"
for bl in /sys/class/backlight/*; do
  [ -d "$bl" ] || continue
  echo "backlight $(basename "$bl"): cur=$(cat "$bl/brightness")/$(cat "$bl/max_brightness") scale=$(cat "$bl/scale" 2>/dev/null || echo N/A)"
done

echo "=== 2. 原厂系统调优核验 (RT uclamp / UFS 5ms / THP / 大小核绑定) ==="
echo "sched_util_clamp_min_rt_default=$(cat /proc/sys/kernel/sched_util_clamp_min_rt_default 2>/dev/null || echo N/A)"
echo "vm.page-cluster=$(cat /proc/sys/vm/page-cluster 2>/dev/null || echo N/A) watermark_scale=$(cat /proc/sys/vm/watermark_scale_factor 2>/dev/null || echo N/A)"
echo "UFS auto_hibern8=$(cat /sys/devices/platform/soc@0/*ufs*/auto_hibern8 2>/dev/null | head -n1) rpm=$(cat /sys/devices/platform/soc@0/*ufs*/rpm_lvl 2>/dev/null | head -n1) spm=$(cat /sys/devices/platform/soc@0/*ufs*/spm_lvl 2>/dev/null | head -n1)"
echo "THP=$(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo N/A)"
echo "steinerd AllowedCPUs=$(systemctl show -p EffectiveCPUs --value steinerd.service 2>/dev/null || echo N/A)"

echo "=== 3. 双电芯状态与 98%->100% 原厂满充驱动日志 ==="
for p in /sys/class/power_supply/bq27z561-{0,1}; do
  [ -d "$p" ] || continue
  echo "$(basename "$p"): cap=$(cat "$p/capacity")% volt=$(cat "$p/voltage_now")uV cur=$(cat "$p/current_now")uA temp=$(cat "$p/temp") status=$(cat "$p/status")"
done
dmesg | grep -iE "xiaomi_mca_chg|sc8541|gt9764|lra|haptic" | tail -n 20 || true

echo "=== 4. steinerd 双光感与原厂曲线日志 ==="
journalctl -u steinerd.service -b --no-pager -n 15 | grep -iE "light|lid|sensor core" || true

echo "=== 5. 三摄识别 + 双摄自动对焦马达 + 小米原厂色彩状态 ==="
braunctl list 2>&1 || true

echo "=== 6. 三摄静音对焦与原厂色彩首拍测试 (带 25s 超时保护) ==="
mkdir -p /home/a/Pictures
for cam in ov50e40 s5kjn5 ov32b40; do
  out="/home/a/Pictures/bixi_v3_${cam}.jpg"
  echo "--- 试拍 $cam -> $out ---"
  timeout 25 sudo -u a braunctl shoot "$cam" "$out" 2>&1 || echo "  [$cam 试拍超时或异常]"
  [ -f "$out" ] && ls -lh "$out"
done
