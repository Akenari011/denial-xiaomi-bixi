#!/system/bin/sh
# Xiaomi MIX Flip 2 (bixi) Slot B lean read-only collector (< 3 MB zipped):
#   1) ONLY bixi's own ACDB (/odm/etc/acdbdata/Mi/*) + sku_sun audio routing XMLs
#      (skips huge unrelated QRD/MTP ACDBs under /vendor/etc/acdbdata)
#   2) Inner & outer QDCM JSONs + /mnt/vendor/persist/display
#   3) Strictly redacted VoLTE/IMS & display diagnostics
# Read-only on system partitions; writes only under /sdcard/Download/bixi_volte_disp.

OUT=/sdcard/Download/bixi_volte_disp
rm -rf "$OUT"
mkdir -p "$OUT/acdb" "$OUT/audio_xml" "$OUT/display" "$OUT/persist_display"

exec 3>&1
LOG="$OUT/summary.txt"
exec > "$LOG" 2>&1

echo "==> 精简版只读采集开始 (仅保留 bixi 本机 ACDB + 音频 XML + QDCM 色准)..." >&3

echo "=== bixi Slot B lean VoLTE + Display collector ($(date)) ==="
echo "fingerprint: $(getprop ro.build.fingerprint)"
echo "hardware: $(getprop ro.hardware) sku: $(getprop ro.boot.hardware.sku)"

echo ""
echo "================ 1. 仅采集 bixi 专属 ACDB (/odm/etc/acdbdata) ================"
echo "--- All ACDB paths (inventory only) ---"
find /odm/etc/acdbdata /vendor/etc/acdbdata -maxdepth 4 -type f \( -name "*.acdb" -o -name "*.qwsp" \) 2>/dev/null | while IFS= read -r p; do
  echo "  $p ($(wc -c < "$p" 2>/dev/null) B)"
done

if [ -d /odm/etc/acdbdata ]; then
  find /odm/etc/acdbdata -maxdepth 4 -type f \( -name "*.acdb" -o -name "*.qwsp" \) 2>/dev/null | sort | while IFS= read -r f; do
    rel=$(echo "$f" | sed 's|^/odm/etc/acdbdata/||; s|/|__|g')
    cp "$f" "$OUT/acdb/$rel" 2>/dev/null && echo "ACDB OK: $f ($(wc -c < "$f" 2>/dev/null) B)"
  done
fi

# Fallback only if /odm/etc/acdbdata had nothing
if [ -z "$(ls -A "$OUT/acdb" 2>/dev/null)" ] && [ -d /vendor/etc/acdbdata ]; then
  find /vendor/etc/acdbdata -maxdepth 4 -type f \( -iname "*mi*acdb*" -o -iname "*bixi*acdb*" -o -iname "*o8*acdb*" -o -iname "*mtp*acdb*" -o -name "workspaceFile.qwsp" \) 2>/dev/null | sort | head -n 6 | while IFS= read -r f; do
    rel=$(echo "$f" | sed 's|^/vendor/etc/acdbdata/||; s|/|__|g')
    cp "$f" "$OUT/acdb/$rel" 2>/dev/null && echo "ACDB FALLBACK OK: $f ($(wc -c < "$f" 2>/dev/null) B)"
  done
fi

echo ""
echo "================ 2. 仅采集 bixi/sun 音频路由与 CS35L43 配置 XML ================"
for dir in /odm/etc/audio/sku_sun /odm/etc/audio /vendor/etc/audio/sku_sun /odm/etc /vendor/etc; do
  if [ -d "$dir" ]; then
    find "$dir" -maxdepth 2 -type f \( \
      -iname "resourcemanager*sun*.xml" -o -iname "resourcemanager*mtp*.xml" -o -iname "resourcemanager.xml" -o \
      -iname "usecaseKvManager*.xml" -o \
      -iname "mixer_paths*sun*.xml" -o -iname "mixer_paths*mtp*.xml" -o \
      -iname "*kvh2xml*.h" -o -iname "*cs35l43*" \
    \) 2>/dev/null | sort | while IFS= read -r f; do
      sz=$(wc -c < "$f" 2>/dev/null || echo 0)
      if [ "$sz" -le 524288 ]; then
        rel=$(echo "$f" | sed 's|^/||; s|/|__|g')
        if [ ! -f "$OUT/audio_xml/$rel" ]; then
          cp "$f" "$OUT/audio_xml/$rel" 2>/dev/null && echo "XML OK: $f ($sz B)"
        fi
      fi
    done
  fi
done

echo ""
echo "================ 3. 仅采集 bixi 内外屏 QDCM 色准 JSON + 单机 persist/display ================"
for f in \
  /odm/etc/display/qdcm_calib_data_xiaomi_o8_42_02_0a_prim_cmd_mode_dsc_dsi_panel.json \
  /odm/etc/display/qdcm_calib_data_xiaomi_o8_42_02_0a_sec_cmd_mode_dsc_dsi_panel_secondary.json \
  /odm/etc/display/*o8* \
  /odm/etc/displayfeature*; do
  if [ -f "$f" ] && [ -r "$f" ]; then
    bn=$(basename "$f")
    if [ ! -f "$OUT/display/$bn" ]; then
      cp "$f" "$OUT/display/$bn" 2>/dev/null && echo "DISP OK: $f ($(wc -c < "$f" 2>/dev/null) B)"
    fi
  fi
done

if [ -d /mnt/vendor/persist/display ]; then
  echo "--- /mnt/vendor/persist/display listing ---"
  ls -la /mnt/vendor/persist/display 2>/dev/null
  find /mnt/vendor/persist/display -maxdepth 3 -type f 2>/dev/null | sort | while IFS= read -r f; do
    sz=$(wc -c < "$f" 2>/dev/null || echo 0)
    if [ "$sz" -le 262144 ]; then
      rel=$(echo "$f" | sed 's|^/mnt/vendor/persist/display/||; s|/|__|g')
      cp "$f" "$OUT/persist_display/$rel" 2>/dev/null && echo "PERSIST DISP OK: $f ($sz B)"
    fi
  done
fi

echo ""
echo "================ 4. 声卡 / 显示 / VoLTE 运行态 (严格脱敏) ================"
cat /proc/asound/cards 2>/dev/null
echo "--- audio/display/volte getprop ---"
getprop 2>/dev/null | grep -iE 'audio\.|vendor\.audio|persist\.vendor\.audio|volte|vonr|ims\.|display|mi\.disp|panel|qdcm|color|hdr|refresh|fps|cs35l43' | grep -ivE 'imei|imsi|iccid|serial|mac|meid|phone|number|msisdn' | sort | head -n 160
if command -v tinymix >/dev/null 2>&1; then
  echo "--- tinymix (CS35L43 / TDM / VA / Voice) ---"
  tinymix 2>/dev/null | grep -iE 'CS35|AMP|PCM|TDM|VA |DEC|DMIC|Voice|TF |TB |B ' | head -n 160
fi

echo "--- dumpsys SurfaceFlinger --display-id ---"
dumpsys SurfaceFlinger --display-id 2>/dev/null
echo "--- dumpsys display (Cutout / Modes / Color / HDR) ---"
dumpsys display 2>/dev/null | grep -iE 'DisplayDeviceInfo|DisplayCutout|roundedCorners|supportedModes|activeMode|colorMode|supportedColorModes|hdrCapabilities|brightnessDefault|RefreshRate' -A 2 | head -n 200
if [ -d /sys/class/mi_display ]; then
  echo "--- /sys/class/mi_display ---"
  for d in /sys/class/mi_display/*; do
    echo "DIR: $d"
    for n in panel_info panel_build_id wp_info gray_scale_info max_brightness brightness_clone disp_param; do
      if [ -r "$d/$n" ]; then
        echo "  $n: $(head -c 512 "$d/$n" 2>/dev/null)"
      fi
    done
  done
fi

redact() {
  sed -E \
    -e 's/[0-9]{7,}/<REDACTED>/g' \
    -e 's/sip:[^[:space:]>;,"]+/sip:<REDACTED>/gi' \
    -e 's/tel:[^[:space:]>;,"]+/tel:<REDACTED>/gi' \
    -e 's/([0-9a-fA-F]{1,4}:){3,}[0-9a-fA-F:]+/<IP6>/g' \
    -e 's/\b([0-9]{1,3}\.){3}[0-9]{1,3}\b/<IP4>/g'
}
echo "--- dumpsys ims ---"
dumpsys ims 2>/dev/null | grep -iE 'Registered|Feature|Voice|Video|Ut|Sms|Capability|Volte|Vonr|Rat|Slot|State|Config|Bearer|Codec|Vops' | head -n 100 | redact
echo "--- dumpsys audio ---"
dumpsys audio 2>/dev/null | grep -iE 'AudioMode|mMode|In communication|Voice|Earpiece|Speaker|Devices|STREAM_VOICE|Communication' | head -n 80 | redact
echo "--- logcat -b radio (IMS/VoLTE/Voice last 150 lines) ---"
logcat -b radio -d 2>/dev/null | grep -iE 'QCRIL_IMS|IMS_CALL|ImsCall|CallSession|VOICE|ORIGINATE|DIAL|INVITE|180|183|200 OK|480|codec|EVS|AMR|VOPS|mbn|pdc|AUDIO|VOICEMMODE' | tail -n 150 | redact

echo ""
echo "================ 5. 产物明细 ================"
du -sh "$OUT" "$OUT"/* 2>/dev/null
ls -lh "$OUT" "$OUT/acdb" "$OUT/audio_xml" "$OUT/display" "$OUT/persist_display" 2>/dev/null

echo "[OK] 精简采集完成! 各目录大小:" >&3
du -sh "$OUT" "$OUT"/* 2>/dev/null >&3
echo "请先删除旧的 bixi_volte_disp*.zip，再在 MT 管理器里将 /sdcard/Download/bixi_volte_disp 压缩为普通单卷 ZIP 上传 (通常 < 3 MB)。" >&3
