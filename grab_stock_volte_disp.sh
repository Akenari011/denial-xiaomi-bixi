#!/system/bin/sh
# Xiaomi MIX Flip 2 (bixi) Slot B read-only collector:
#   1) Stock ACDB + AudioReach/PAL routing XMLs (for VoLTE voice.bin & VoiceCall.conf)
#   2) Stock inner/outer QDCM color calibration JSONs + persist/display + display geometry
#   3) Strictly redacted VoLTE/IMS & audio runtime diagnostics
# Read-only on system partitions; writes only under /sdcard/Download/bixi_volte_disp.

OUT=/sdcard/Download/bixi_volte_disp
rm -rf "$OUT"
mkdir -p "$OUT/acdb" "$OUT/audio_xml" "$OUT/display" "$OUT/persist_display"

exec 3>&1
LOG="$OUT/summary.txt"
exec > "$LOG" 2>&1

echo "==> 正在只读采集原厂 ACDB、音频路由、内外屏 QDCM 色准与 VoLTE/显示信息..." >&3

echo "=== bixi Slot B VoLTE + Display collector ($(date)) ==="
echo "fingerprint: $(getprop ro.build.fingerprint)"
echo "hardware: $(getprop ro.hardware) sku: $(getprop ro.boot.hardware.sku)"

echo ""
echo "================ 1. 收集原厂 ACDB 与 AudioReach 路由配置 ================"
for base in /odm/etc /vendor/etc; do
  if [ -d "$base" ]; then
    find "$base" -maxdepth 5 -type f \( \
      -name "*.acdb" -o -name "*.qwsp" \
    \) 2>/dev/null | sort | while IFS= read -r f; do
      rel=$(echo "$f" | sed 's|^/||; s|/|__|g')
      if cp "$f" "$OUT/acdb/$rel" 2>/dev/null; then
        echo "ACDB OK: $f ($(wc -c < "$f" 2>/dev/null) B)"
      fi
    done
    find "$base" -maxdepth 5 -type f \( \
      -iname "*resourcemanager*" -o -iname "*usecaseKvManager*" -o \
      -iname "*mixer_paths*" -o -iname "*audio_platform_info*" -o \
      -iname "*backend_conf*" -o -iname "*kvh2xml*" -o \
      -iname "*cs35l43*" -o -iname "*pal*" -o -iname "*sound_trigger*" \
    \) 2>/dev/null | sort | while IFS= read -r f; do
      sz=$(wc -c < "$f" 2>/dev/null || echo 0)
      if [ "$sz" -le 1048576 ]; then
        rel=$(echo "$f" | sed 's|^/||; s|/|__|g')
        if cp "$f" "$OUT/audio_xml/$rel" 2>/dev/null; then
          echo "XML OK: $f ($sz B)"
        fi
      fi
    done
  fi
done

echo ""
echo "================ 2. 收集原厂内外屏 QDCM 色准校色 JSON 与单机 persist ================"
for f in \
  /odm/etc/display/qdcm_calib_data_xiaomi_o8_42_02_0a_prim_cmd_mode_dsc_dsi_panel.json \
  /odm/etc/display/qdcm_calib_data_xiaomi_o8_42_02_0a_sec_cmd_mode_dsc_dsi_panel_secondary.json \
  /odm/etc/display/*o8* \
  /vendor/etc/display/*o8* \
  /odm/etc/displayfeature* \
  /odm/etc/display/*xml \
  /odm/etc/display/*json; do
  if [ -f "$f" ] && [ -r "$f" ]; then
    bn=$(basename "$f")
    if [ ! -f "$OUT/display/$bn" ]; then
      if cp "$f" "$OUT/display/$bn" 2>/dev/null; then
        echo "DISP OK: $f ($(wc -c < "$f" 2>/dev/null) B)"
      fi
    fi
  fi
done

if [ -d /mnt/vendor/persist/display ]; then
  echo "--- /mnt/vendor/persist/display listing ---"
  ls -la /mnt/vendor/persist/display 2>/dev/null
  find /mnt/vendor/persist/display -maxdepth 3 -type f 2>/dev/null | sort | while IFS= read -r f; do
    sz=$(wc -c < "$f" 2>/dev/null || echo 0)
    if [ "$sz" -le 524288 ]; then
      rel=$(echo "$f" | sed 's|^/mnt/vendor/persist/display/||; s|/|__|g')
      cp "$f" "$OUT/persist_display/$rel" 2>/dev/null && echo "PERSIST DISP OK: $f ($sz B)"
    fi
  done
fi

echo ""
echo "================ 3. 声卡与混音器/功放路由状态 ================"
cat /proc/asound/cards 2>/dev/null
echo "--- audio/display/volte getprop ---"
getprop 2>/dev/null | grep -iE 'audio\.|vendor\.audio|persist\.vendor\.audio|volte|vonr|ims\.|display|mi\.disp|panel|qdcm|color|hdr|refresh|fps|cs35l43' | grep -ivE 'imei|imsi|iccid|serial|mac|meid|phone|number|msisdn' | sort | head -n 200
if command -v tinymix >/dev/null 2>&1; then
  echo "--- tinymix (CS35L43 / TDM / VA / Voice) ---"
  tinymix 2>/dev/null | grep -iE 'CS35|AMP|PCM|TDM|VA |DEC|DMIC|Voice|BT |TF |TB |B ' | head -n 200
fi

echo ""
echo "================ 4. 屏幕显示几何/模式/色域/圆角/挖孔状态 ================"
dumpsys SurfaceFlinger --display-id 2>/dev/null
echo "--- dumpsys display (DisplayDeviceInfo / Cutout / Modes / Color / HDR) ---"
dumpsys display 2>/dev/null | grep -iE 'DisplayDeviceInfo|DisplayCutout|roundedCorners|supportedModes|activeMode|colorMode|supportedColorModes|hdrCapabilities|brightnessDefault|mDisplayInfo|RefreshRate|frameRate' -A 2 | head -n 260
if [ -d /sys/class/mi_display ]; then
  echo "--- /sys/class/mi_display ---"
  for d in /sys/class/mi_display/*; do
    echo "DIR: $d"
    for n in panel_info panel_build_id wp_info gray_scale_info panel_event max_brightness brightness_clone disp_param; do
      if [ -r "$d/$n" ]; then
        echo "  $n: $(head -c 512 "$d/$n" 2>/dev/null)"
      fi
    done
  done
fi

echo ""
echo "================ 5. VoLTE / IMS 运行态与通话音频状态 (严格脱敏) ================"
redact() {
  sed -E \
    -e 's/[0-9]{7,}/<REDACTED>/g' \
    -e 's/sip:[^[:space:]>;,"]+/sip:<REDACTED>/gi' \
    -e 's/tel:[^[:space:]>;,"]+/tel:<REDACTED>/gi' \
    -e 's/([0-9a-fA-F]{1,4}:){3,}[0-9a-fA-F:]+/<IP6>/g' \
    -e 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<IP4>/g'
}
echo "--- dumpsys ims (filtered) ---"
dumpsys ims 2>/dev/null | grep -iE 'Registered|Feature|Voice|Video|Ut|Sms|Capability|Volte|Vonr|Rat|Slot|State|Config|Bearer|Codec|Vops' | head -n 120 | redact
echo "--- dumpsys audio (communication / mode / devices) ---"
dumpsys audio 2>/dev/null | grep -iE 'AudioMode|mMode|In communication|Voice|Earpiece|Speaker|Devices|STREAM_VOICE|SCO|Communication' | head -n 100 | redact
echo "--- logcat -b radio (IMS/VoLTE/Voice last 160 lines) ---"
logcat -b radio -d 2>/dev/null | grep -iE 'QCRIL_IMS|IMS_CALL|ImsCall|CallSession|VOICE|ORIGINATE|DIAL|INVITE|180|183|200 OK|480|codec|EVS|AMR|VOPS|mbn|pdc|AUDIO|VOICEMMODE' | tail -n 160 | redact

echo ""
echo "================ 6. 产物清单 ================"
du -sh "$OUT" "$OUT"/* 2>/dev/null
ls -lh "$OUT" "$OUT/acdb" "$OUT/display" "$OUT/persist_display" 2>/dev/null

echo "[OK] 采集完成! 目录: $OUT" >&3
du -sh "$OUT" "$OUT"/* 2>/dev/null >&3
echo "请用 MT 管理器长按 /sdcard/Download/bixi_volte_disp -> 压缩为 bixi_volte_disp.zip 上传即可。" >&3
