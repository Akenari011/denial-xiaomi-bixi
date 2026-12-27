#!/system/bin/sh
# Pure read-only collector for stock HyperOS auto-brightness curve, dual ALS weights & TCS3720 sensor configs.
OUT=/sdcard/Download/bixi_stock_brightness.txt
exec > "$OUT" 2>&1

echo "================ 1. 自动亮度 / 双光感配置文件清单 ================"
find /odm/etc /vendor/etc /product/etc /system_ext/etc /system/etc -maxdepth 4 -iname "*display*" -o -iname "*bright*" -o -iname "*lux*" -o -iname "*als*" -o -iname "*tcs3720*" -o -iname "*light*" 2>/dev/null | sort

echo ""
echo "================ 2. DISPLAYCONFIG / AUTOBRIGHTNESS XML & JSON ================"
for f in /odm/etc/displayconfig/* /vendor/etc/displayconfig/* /product/etc/displayconfig/* /odm/etc/display/* /vendor/etc/display/* /odm/etc/*bright* /vendor/etc/*bright* /product/etc/*bright* /odm/etc/device_features/*; do
  if [ -f "$f" ] && [ -r "$f" ]; then
    sz=$(wc -c < "$f" 2>/dev/null)
    echo ">>> FILE: $f ($sz B)"
    head -c 32000 "$f"
    echo ""
  fi
done

echo ""
echo "================ 3. TCS3720 前后光感 SENSOR JSON 配置 ================"
for f in /vendor/etc/sensors/config/*tcs3720* /vendor/etc/sensors/config/*als* /vendor/etc/sensors/config/*light* /odm/etc/sensors/config/*als* /odm/etc/sensors/config/*tcs3720* /mnt/vendor/persist/sensors/registry/registry/*als* /mnt/vendor/persist/sensors/registry/registry/*tcs3720* /mnt/vendor/persist/sensors/registry/registry/*light*; do
  if [ -f "$f" ] && [ -r "$f" ]; then
    sz=$(wc -c < "$f" 2>/dev/null)
    echo ">>> SENSOR FILE: $f ($sz B)"
    head -c 16000 "$f"
    echo ""
  fi
done

echo ""
echo "================ 4. DUMPSYS DISPLAY 自动亮度曲线与前后光感实况 ================"
dumpsys display 2>/dev/null | grep -iE 'AutoBrightness|Spline|AmbientLux|BackLux|RearLux|FrontLux|Hysteresis|Brightening|Darkening|BrightnessCurve|mShortTermModel|Nit|DisplayDeviceConfig|LuxLevels|BrightnessLevels|mAmbientLightSensor|mAssist' -A 2 -B 1 | head -n 350

echo ""
echo "================ 5. DUMPSYS DISPLAY 完整 DisplayDeviceConfig 片段 ================"
dumpsys display 2>/dev/null | sed -n '/DisplayDeviceConfig/,/DisplayPowerController/p' | head -n 250
