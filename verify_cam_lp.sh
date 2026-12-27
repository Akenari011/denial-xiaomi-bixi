#!/usr/bin/env bash
set -euo pipefail

echo "=== 1. 内核 / cmdline / CMA / 基础外设 (WiFi/声卡/指纹) ==="
uname -a
cat /proc/cmdline
grep -i cma /proc/meminfo || true
ip -br link show wlan0 2>/dev/null || echo "wlan0: missing"
cat /proc/asound/cards 2>/dev/null || echo "no soundcards"
systemctl is-active gf3626-qtee-resident.service steinerd.service braun.service 2>/dev/null | paste -sd' ' - || true

echo "=== 2. 电源域常亮数量对比 (去 clk/pd_ignore_unused 之前为 19 个) + 瞬时电流 ==="
if [ -r /sys/kernel/debug/pm_genpd/pm_genpd_summary ]; then
  awk '$2=="on"{c++; print "  ON:", $1, $3} END{printf "  genpd_on=%d\n", c+0}' /sys/kernel/debug/pm_genpd/pm_genpd_summary
fi
c0=$(cat /sys/class/power_supply/bq27z561-0/current_now 2>/dev/null || echo 0)
c1=$(cat /sys/class/power_supply/bq27z561-1/current_now 2>/dev/null || echo 0)
awk -v a="$c0" -v b="$c1" 'BEGIN{printf "  IBAT_SUM=%.1f mA (cell0=%.1f, cell1=%.1f)\n",(a+b)/1000,a/1000,b/1000}'

echo "=== 3. 三摄内核探测日志 (PM8010M / CAMSS / CSIPHY / CCI / OV32B40 / S5KJN5 / OV50E40 / GT9764) ==="
dmesg | grep -iE 'camss|csiphy|ov32b40|s5kjn5|ov50e40|gt9764|pm8010|camera_wide|cci|mclk|titan_top' | tail -n 60 || true

echo "=== 4. 媒体拓扑与 braunctl 识别结果 ==="
ls -l /dev/media* /dev/video* /dev/v4l-subdev* 2>/dev/null | head -n 30 || echo "no /dev/media*"
if command -v braunctl >/dev/null 2>&1; then
  braunctl list 2>&1 || true
else
  echo "braunctl not installed"
fi
