#!/system/bin/sh
# Pure read-only collector for Xiaomi MIX Flip 2 (bixi) on Stock HyperOS (Slot B).
# Never writes to any block device or system partition.

OUT=/sdcard/Download/bixi_stock_dump.txt
run_dump() {
echo "=== 1. 原厂 Power Supply 全量状态 (重点看 90-100% 充放电与 FV/FCC/ICL) ==="
for d in /sys/class/power_supply/*; do
  [ -d "$d" ] || continue
  name=$(basename "$d")
  echo "--- psy: $name ---"
  for k in status online present type real_type usb_type charge_type capacity capacity_raw \
           voltage_now voltage_max voltage_max_design current_now current_max \
           constant_charge_voltage constant_charge_voltage_max constant_charge_current \
           constant_charge_current_max input_current_limit charge_control_limit \
           charge_term_current charge_full charge_full_design charge_counter temp \
           batt_fv fv fcc icl iterm vbus ibus soc_decimal fastcharge_mode \
           input_suspend charging_enabled battery_charging_enabled; do
    if [ -r "$d/$k" ]; then
      v=$(cat "$d/$k" 2>/dev/null | tr '\n' ' ')
      [ -n "$v" ] && echo "  $k=$v"
    fi
  done
done

echo ""
echo "=== 2. 原厂小米 MCA / qcom-battery / xm_power sysfs 与 debugfs 投票器 ==="
for base in /sys/class/qcom-battery /sys/class/xm_power /sys/class/mca* /sys/devices/platform/soc/*mca*; do
  [ -d "$base" ] || continue
  echo "--- dir: $base ---"
  ls -la "$base" 2>/dev/null | head -n 40
  for f in "$base"/*; do
    [ -f "$f" ] && [ -r "$f" ] || continue
    bn=$(basename "$f")
    case "$bn" in
      uevent|modalias|driver_override|power) continue ;;
    esac
    v=$(head -c 160 "$f" 2>/dev/null | tr '\n' ' ')
    [ -n "$v" ] && echo "  $bn=$v"
  done
done

if [ -d /sys/kernel/debug/votable ]; then
  echo "--- debugfs votables (FV/FCC/ICL/ITERM/CHG) ---"
  for vdir in /sys/kernel/debug/votable/*; do
    [ -d "$vdir" ] || continue
    vn=$(basename "$vdir")
    case "$vn" in
      *FV*|*FCC*|*ICL*|*ITERM*|*CHG*|*BATT*|*USB*|*CP*|*BUCK*|*XM*|*MCA*)
        echo "  [votable $vn]"
        cat "$vdir/status" 2>/dev/null | head -n 20
        ;;
    esac
  done
fi

echo ""
echo "=== 3. 原厂小米充电策略配置文件 (FV/ITERM/95-100% 截断与满充逻辑) ==="
find /vendor/etc /odm/etc /product/etc -maxdepth 4 \( -iname '*mca*' -o -iname '*chg*' -o -iname '*batt*' -o -iname '*power*' -o -iname '*sc8541*' -o -iname '*sc7601*' \) 2>/dev/null | head -n 60
for f in $(find /vendor/etc /odm/etc -maxdepth 4 -type f \( -iname '*mca*cfg*' -o -iname '*smartchg*' -o -iname '*strategy*' -o -iname '*batt*' -o -iname '*fv*' \) 2>/dev/null | head -n 12); do
  echo "--- file: $f ---"
  grep -iE 'fv|vterm|iterm|taper|rechg|full|4500|4530|4550|4580|4600|sc7601|sc8541|98|99|100' "$f" 2>/dev/null | head -n 30 || true
done

echo ""
echo "=== 4. 原厂 dmesg 充电策略与 SC7601/SC8541/MCA 实时日志 (末 50 行) ==="
dmesg 2>/dev/null | grep -iE 'mca_|strategy_|sc8541|sc7601|bq27z561|vterm|iterm|taper|chg_full|rechg|buck_chg|fv=' | tail -n 50 || true

echo ""
echo "=== 5. 顺手采集原厂相机马达与 I2C 设备状态 + 原厂功耗休眠基线 ==="
dmesg 2>/dev/null | grep -iE 'gt9764|ak7316|ak7323|ovx8000|s5kjn5|ov32b40|cam_actuator|cam_ois' | tail -n 30 || true
echo "--- 原厂 cmdline ---"
cat /proc/cmdline 2>/dev/null || true
echo "--- 原厂 rpmh master_stats ---"
cat /sys/power/rpmh_stats/master_stats 2>/dev/null || cat /sys/kernel/debug/qcom_stats/master_stats 2>/dev/null || true
if [ -r /sys/kernel/debug/pm_genpd/pm_genpd_summary ]; then
  awk '$2=="on"{c++} END{printf "stock_genpd_on=%d\n", c+0}' /sys/kernel/debug/pm_genpd/pm_genpd_summary 2>/dev/null || true
fi

echo "=== 采集完成！结果已同步保存到 $OUT ==="
}
run_dump 2>&1 | tee "$OUT"
