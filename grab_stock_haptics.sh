#!/system/bin/sh
# Xiaomi MIX Flip 2 (bixi) Slot-B 马达调教与原厂波形纯只读采集脚本 (零写入任何系统分区)
OUT="/sdcard/Download/bixi_stock_haptics"
TXT="/sdcard/Download/bixi_stock_haptics.txt"
ZIP="/sdcard/Download/bixi_stock_haptics.zip"
rm -rf "$OUT" "$TXT" "$ZIP"
mkdir -p "$OUT"

{
  echo "=== bixi Slot-B Haptics Dump ($(date)) ==="
  echo "--- 1. dmesg haptics / f0 / brake / sdam ---"
  dmesg 2>/dev/null | grep -iE "haptic|vibrat|lra|f0|brake|hap530|richtap|aac" | tail -n 120

  echo "--- 2. sysfs vibrator / haptics 属性值 ---"
  for d in /sys/class/leds/vibrator /sys/class/qcom-haptics /sys/bus/platform/devices/*haptic* /sys/bus/spmi/devices/*haptic*; do
    [ -e "$d" ] || continue
    echo "DIR: $d"
    for f in "$d"/*; do
      [ -f "$f" ] && [ -r "$f" ] || continue
      val="$(head -c 200 "$f" 2>/dev/null | tr '\n\0' '  ')"
      echo "  $(basename "$f") = $val"
    done
  done

  echo "--- 3. persist 与系统内马达/波形/RichTap 文件清单 ---"
  find /mnt/vendor/persist /odm/etc /odm/firmware /vendor/etc /vendor/firmware \
    -maxdepth 4 \( -iname '*hap*' -o -iname '*vib*' -o -iname '*richtap*' -o -iname '*lra*' -o -iname '*motor*' -o -iname '*effect*.bin' -o -iname '*rtp*' -o -iname '*f0*' \) \
    -ls 2>/dev/null | head -n 120

  echo "--- 4. getprop vibrator / haptics / richtap ---"
  getprop 2>/dev/null | grep -iE "hap|vib|richtap|motor|lra"

  echo "--- 5. HAP_CFG (0xf000..0xf090) & HAP_PTN (0xf100..0xf1b0) 寄存器快照 (如 debugfs 可读) ---"
  for rg in /sys/kernel/debug/regmap/spmi*; do
    [ -d "$rg" ] || continue
    if [ -r "$rg/registers" ]; then
      hit="$(grep -iE '^0?f0[0-9a-f]{2}:|^0?f1[0-9a-f]{2}:|^0?9d[4-7][0-9a-f]:' "$rg/registers" 2>/dev/null | head -n 160)"
      if [ -n "$hit" ]; then
        echo "REGMAP: $rg"
        echo "$hit"
      fi
    fi
  done
} > "$TXT" 2>&1

cp -a "$TXT" "$OUT/summary.txt" 2>/dev/null || true

# 只读复制小尺寸马达波形与配置 (< 2MB 单个文件)
for base in /mnt/vendor/persist /odm/etc /odm/firmware /vendor/etc /vendor/firmware; do
  [ -d "$base" ] || continue
  find "$base" -maxdepth 4 -type f -size -2048k \
    \( -iname '*hap*' -o -iname '*vib*' -o -iname '*richtap*' -o -iname '*lra*' -o -iname '*effect*' -o -iname '*rtp*' -o -iname '*f0*' \) \
    2>/dev/null | while IFS= read -r src; do
      rel="$(echo "$src" | sed 's#^/##; s#/#__#g')"
      cp -a "$src" "$OUT/$rel" 2>/dev/null || true
    done
done

tar -czf "$ZIP" -C /sdcard/Download bixi_stock_haptics 2>/dev/null || cp -a "$TXT" "$ZIP"
rm -rf "$OUT"
ls -lh "$TXT" "$ZIP"
echo "完成！请上传 /sdcard/Download/bixi_stock_haptics.zip (或 .txt)"
