#!/system/bin/sh
# Pure read-only goldmine collector on Stock HyperOS (Slot B) for bixi:
#   1) 98-100% charging (xm_power/*, FV/ITERM/SC7601, stock mca DT & subpmic module)
#   2) Camera stock calibration & actuator damping (sensormodule/actuator/tuned)
#   3) VoLTE/IMS stock daemons, properties & sanitized radio logs (phone numbers masked)
# Never modifies any system partition or block device.

OUT_TXT=/sdcard/Download/bixi_stock_goldmine.txt
OUT_TAR=/sdcard/Download/bixi_stock_cam_chg.tar.gz
STAGE=/data/local/tmp/bixi_goldmine_stage

redact() {
  # Mask any 7+ consecutive digits (phone numbers, IMSI, IMEI, ICCID)
  sed -E 's/[0-9]{7,}/<REDACTED>/g'
}

run_collect() {
echo "================ 1. 充电 98-100% 核心：/sys/class/xm_power/* 全量只读 ================"
for sub in charger battery loadsw_master cp_master cp_slave fg_master fg_slave fuelgauge typec hw_monitor; do
  dir="/sys/class/xm_power/$sub"
  [ -d "$dir" ] || continue
  echo "--- xm_power/$sub ---"
  for f in "$dir"/*; do
    [ -f "$f" ] && [ -r "$f" ] || continue
    bn=$(basename "$f")
    case "$bn" in uevent|modalias|driver_override) continue ;; esac
    v=$(head -c 200 "$f" 2>/dev/null | tr '\n' ' ')
    [ -n "$v" ] && echo "  $bn=$v"
  done
done

echo ""
echo "================ 2. 原厂 MCA 充电策略设备树 (FV/ITERM/SC7601/98-100%) ================"
for node in /proc/device-tree/soc/*mca* /proc/device-tree/soc/*sc7601* /proc/device-tree/soc/*sc8541* /proc/device-tree/soc/*buckchg*; do
  [ -d "$node" ] || continue
  echo "  DT node: $node"
done
for prop in $(find /proc/device-tree/soc -maxdepth 3 \( -iname '*fv*' -o -iname '*vterm*' -o -iname '*iterm*' -o -iname '*rechg*' -o -iname '*taper*' -o -iname '*jeita*' -o -iname '*step*' -o -iname '*sc7601*' \) 2>/dev/null | head -n 60); do
  [ -f "$prop" ] || continue
  sz=$(wc -c < "$prop" 2>/dev/null || echo 0)
  if [ "$sz" -gt 0 ] && [ "$sz" -le 128 ]; then
    hex=$(od -An -tx1 "$prop" 2>/dev/null | tr -s ' \n' ' ')
    echo "  $prop (${sz}B): $hex"
  else
    echo "  $prop (${sz}B)"
  fi
done

echo ""
echo "================ 3. 原厂已加载充电/相机内核模块清单 ================"
lsmod 2>/dev/null | grep -iE 'mca|subpmic|sc7601|sc8541|bq27|cam|actuator|gt9764|ak73|pmic_glink|qti_battery' || true
find /vendor/lib/modules /vendor_dlkm/lib/modules /odm/lib/modules -type f \( -iname '*subpmic*' -o -iname '*buckchg*' -o -iname '*sc7601*' -o -iname '*sc8541*' -o -iname '*strategy_fg*' -o -iname '*quick_charge*' \) 2>/dev/null | head -n 40

echo ""
echo "================ 4. 原厂相机配置文件大小清单 ================"
ls -lh /odm/lib64/camera/*bixi* /vendor/lib64/camera/*bixi* 2>/dev/null || true
find /odm/etc/camera /vendor/etc/camera -maxdepth 3 -type f 2>/dev/null | head -n 40

echo ""
echo "================ 5. 原厂 VoLTE / IMS 守护进程、属性与音频/基带配置 ================"
echo "--- 运行中 IMS / RIL / Modem / Audio 守护进程 ---"
ps -ef 2>/dev/null | grep -iE 'ims|qcril|rild|telephony|cnd|netmgr|rmt|tftp|audio|qti\.ims|vendor\.qti\.hardware\.radio|telecom' | grep -v grep | redact || true

echo "--- 原厂 IMS / VoLTE / Carrier / MBN 关键属性 ---"
getprop 2>/dev/null | grep -iE 'ims|volte|vonr|vilte|wfc|vt\.|carrier|mbn|qcril|ril\.|persist\.vendor\.radio|persist\.dbg|persist\.radio\.multisim|ro\.telephony|voice\.path|use_voip' | grep -viE 'imei|imsi|iccid|serial|msisdn|phone_num|line1' | redact | sort | head -n 150 || true

echo "--- 原厂双卡语音/IMS 注册状态 (dumpsys telephony.registry / ims 摘要，已脱敏) ---"
dumpsys isub 2>/dev/null | grep -iE 'simSlot|mcc|mnc|carrier|displayName|subId|isEmbedded' | redact | head -n 40 || true
dumpsys phone 2>/dev/null | grep -iE 'mImsRegistered|mVoiceRegState|mDataRegState|isVolte|isWifiCalling|mServiceState|imsFeature|RegTech' | redact | head -n 40 || true

echo "--- 原厂 radio logcat 中 IMS / VoLTE / 通话拨出关键事件 (末 250 行，已脱敏) ---"
logcat -b radio -d 2>/dev/null | grep -iE 'ims|volte|sip|rtp|sdp|qmi|voice|dial|originate|call_state|codec|amr|evs|audio|sub|mbn|pdc|handover|480|403|408|180|183|200|invite|ring|alert|connect' | tail -n 250 | redact || true

echo "--- 原厂 MBN / IMS / qcril / 语音音频配置路径 ---"
find /vendor/etc/data /vendor/etc/ims /odm/etc /vendor/rfs /data/vendor/modem_config -maxdepth 4 \( -iname '*ims*' -o -iname '*volte*' -o -iname '*mbn*' -o -iname '*carrier*' -o -iname '*qcril*' -o -iname '*hk*' -o -iname '*unicom*' -o -iname '*cu*' \) 2>/dev/null | redact | head -n 60 || true
echo "--- 原厂 VoLTE 音频/RTP 服务二进制与配置文件清单 ---"
ls -la /vendor/bin/*ims* /vendor/bin/*qcril* /vendor/bin/*cnd* /vendor/bin/*netmgr* /system_ext/bin/*ims* 2>/dev/null || true
echo "--- 原厂 mem_sleep / cpuidle / rpmh_stats / wakeup_sources Top15 ---"
cat /sys/power/mem_sleep 2>/dev/null || true
head -n 1 /sys/devices/system/cpu/cpu0/cpuidle/state*/name 2>/dev/null || true
cat /sys/kernel/debug/rpmh_stats/master_stats /sys/power/system_sleep/stats 2>/dev/null || true
if [ -r /sys/kernel/debug/wakeup_sources ]; then
  sort -k7 -nr /sys/kernel/debug/wakeup_sources 2>/dev/null | head -n 16 || true
fi

echo ""
echo "================ 6. 打包原厂核心相机配置与充电模块 (纯只读复制) ================"
rm -rf "$STAGE"
mkdir -p "$STAGE/camera" "$STAGE/chg_ko" "$STAGE/cam_etc"

# 复制相机 sensormodule / actuator / eeprom / tuned (单文件 <= 16MB 均纳入)
for f in /odm/lib64/camera/com.qti.sensormodule.bixi_*.bin \
         /odm/lib64/camera/com.qti.actuator.bixi_*.so \
         /odm/lib64/camera/com.qti.tuned.bixi_*.bin \
         /odm/lib64/camera/com.qti.sensor.bixi_*.so; do
  [ -f "$f" ] || continue
  sz=$(wc -c < "$f" 2>/dev/null || echo 0)
  if [ "$sz" -le 16777216 ]; then
    cp "$f" "$STAGE/camera/" 2>/dev/null || true
    echo "  [已打包相机] $(basename "$f") ($((sz/1024)) KB)"
  else
    echo "  [跳过过大] $(basename "$f") ($((sz/1048576)) MB)"
  fi
done

for f in /odm/etc/camera/*.xml /odm/etc/camera/*.json /odm/etc/camera/*.txt /vendor/etc/camera/camxoverridesettings.txt; do
  [ -f "$f" ] && cp "$f" "$STAGE/cam_etc/" 2>/dev/null || true
done

# 复制原厂充电关键 .ko (用于精准确认 FV/ITERM GLINK prop_id 与 SC7601 寄存器)
for f in $(find /vendor/lib/modules /vendor_dlkm/lib/modules /odm/lib/modules -type f \( -iname '*subpmic*.ko' -o -iname '*buckchg*.ko' -o -iname '*sc7601*.ko' -o -iname '*strategy_fg*.ko' \) 2>/dev/null); do
  cp "$f" "$STAGE/chg_ko/" 2>/dev/null || true
  echo "  [已打包充电模块] $(basename "$f")"
done

tar -czf "$OUT_TAR" -C "$STAGE" . 2>/dev/null || true
rm -rf "$STAGE"
ls -lh "$OUT_TXT" "$OUT_TAR" 2>/dev/null || true
echo "=== 全部采集完成！请将上面两个文件传给我： ==="
echo "  1) $OUT_TXT"
echo "  2) $OUT_TAR"
}

run_collect 2>&1 | tee "$OUT_TXT"
