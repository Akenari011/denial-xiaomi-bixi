#!/system/bin/sh
# Pure read-only stock HyperOS tuner/config collector for Xiaomi MIX Flip 2 (bixi).
# Never modifies any partition or system file; writes only to /sdcard/Download/.

OUT=/sdcard/Download/bixi_stock_tune_all.txt
exec > "$OUT" 2>&1

echo "================ 1. BUILD / DEVICE / IMS / VOLTE 属性 ================"
getprop | grep -iE 'ro\.build\.(id|version\.release|version\.sdk|fingerprint|display)|ro\.product\.(manufacturer|model|device|name)|persist\.vendor\.radio|persist\.radio\.mbn|ims|volte|vonr|audio\.voice|ro\.vendor\.audio' | sed -E 's/[0-9]{10,}/<REDACTED>/g'

echo ""
echo "================ 2. CPU 调频 / WALT / SCHEDUTIL / CPUIDLE / CAPACITY ================"
for p in /sys/devices/system/cpu/cpufreq/policy*; do
  [ -d "$p" ] || continue
  echo "--- $p ---"
  for f in related_cpus affected_cpus scaling_governor scaling_min_freq scaling_max_freq scaling_available_frequencies cpuinfo_min_freq cpuinfo_max_freq transition_latency; do
    [ -r "$p/$f" ] && echo "  $f=$(cat "$p/$f" 2>/dev/null)"
  done
  for g in "$p"/schedutil/* "$p"/walt/*; do
    [ -f "$g" ] && [ -r "$g" ] && echo "  $(basename "$(dirname "$g")")/$(basename "$g")=$(cat "$g" 2>/dev/null | tr '\n' ' ')"
  done
done
echo "--- cpu_capacity & topology ---"
for c in /sys/devices/system/cpu/cpu[0-9]; do
  [ -d "$c" ] || continue
  echo "  $(basename "$c"): cap=$(cat "$c/cpu_capacity" 2>/dev/null) pkg=$(cat "$c/topology/physical_package_id" 2>/dev/null) clus=$(cat "$c/topology/cluster_id" 2>/dev/null)"
done
echo "--- cpuidle states (cpu0 & cpu6) ---"
for c in cpu0 cpu6; do
  for s in /sys/devices/system/cpu/$c/cpuidle/state*; do
    [ -d "$s" ] && echo "  $c/$(basename "$s"): name=$(cat "$s/name" 2>/dev/null) desc=$(cat "$s/desc" 2>/dev/null) lat=$(cat "$s/latency" 2>/dev/null) res=$(cat "$s/residency" 2>/dev/null) dis=$(cat "$s/disable" 2>/dev/null) usage=$(cat "$s/usage" 2>/dev/null)"
  done
done

echo ""
echo "================ 3. 调度器 / UCLAMP / CPUSET / WALT / SCHED_BOOST ================"
for f in /proc/sys/kernel/sched_* /proc/sys/walt/*; do
  [ -f "$f" ] && [ -r "$f" ] && echo "  $f=$(cat "$f" 2>/dev/null | tr '\n' ' ')"
done
echo "--- cpuctl uclamp & shares ---"
for f in /dev/cpuctl/*/cpu.uclamp.* /dev/cpuctl/cpu.uclamp.* /dev/cpuctl/*/cpu.shares /dev/cpuset/*/cpus /dev/cpuset/*/mems; do
  [ -f "$f" ] && [ -r "$f" ] && echo "  $f=$(cat "$f" 2>/dev/null)"
done

echo ""
echo "================ 4. VM / ZRAM / MGLRU / THP / UFS 4.0 ================"
for f in swappiness vfs_cache_pressure dirty_ratio dirty_background_ratio dirty_expire_centisecs dirty_writeback_centisecs page-cluster watermark_scale_factor min_free_kbytes extra_free_kbytes stat_interval watermark_boost_factor; do
  [ -r "/proc/sys/vm/$f" ] && echo "  vm.$f=$(cat "/proc/sys/vm/$f" 2>/dev/null)"
done
for f in /sys/kernel/mm/lru_gen/* /sys/kernel/mm/transparent_hugepage/enabled /sys/kernel/mm/transparent_hugepage/defrag; do
  [ -f "$f" ] && [ -r "$f" ] && echo "  $f=$(cat "$f" 2>/dev/null | tr '\n' ' ')"
done
for f in comp_algorithm disksize max_comp_streams mm_stat backing_dev; do
  [ -r "/sys/block/zram0/$f" ] && echo "  zram0.$f=$(cat "/sys/block/zram0/$f" 2>/dev/null)"
done
echo "--- UFS sda queue & ufshc pm ---"
for f in scheduler nr_requests read_ahead_kb rq_affinity nomerges add_random iostats wbt_lat_usec; do
  [ -r "/sys/block/sda/queue/$f" ] && echo "  sda.$f=$(cat "/sys/block/sda/queue/$f" 2>/dev/null)"
done
for f in /sys/devices/platform/soc/*.ufshc/auto_hibern8 /sys/devices/platform/soc/*.ufshc/clkgate_enable /sys/devices/platform/soc/*.ufshc/rpm_lvl /sys/devices/platform/soc/*.ufshc/spm_lvl /sys/devices/platform/soc/*.ufshc/wb_on /sys/devices/platform/soc/*.ufshc/wb_cur_buf /sys/devices/platform/soc/*.ufshc/device_descriptor/*; do
  [ -f "$f" ] && [ -r "$f" ] && echo "  $f=$(cat "$f" 2>/dev/null | tr '\n' ' ')"
done

echo ""
echo "================ 5. GPU / DDR / LLCC / BUS DEVFREQ ================"
for d in /sys/class/devfreq/*; do
  [ -d "$d" ] || continue
  echo "  $(basename "$d"): gov=$(cat "$d/governor" 2>/dev/null) min=$(cat "$d/min_freq" 2>/dev/null) max=$(cat "$d/max_freq" 2>/dev/null) cur=$(cat "$d/cur_freq" 2>/dev/null) avail=$(cat "$d/available_frequencies" 2>/dev/null)"
done
for f in /sys/class/kgsl/kgsl-3d0/default_pwrlevel /sys/class/kgsl/kgsl-3d0/min_pwrlevel /sys/class/kgsl/kgsl-3d0/max_pwrlevel /sys/class/kgsl/kgsl-3d0/idle_timer /sys/class/kgsl/kgsl-3d0/bus_split /sys/class/kgsl/kgsl-3d0/throttling /sys/class/kgsl/kgsl-3d0/gpu_available_frequencies; do
  [ -r "$f" ] && echo "  kgsl/$(basename "$f")=$(cat "$f" 2>/dev/null)"
done

echo ""
echo "================ 6. 线性马达 (PMIH0108) & 三扬声器 (CS35L43) 校准 ================"
for f in /sys/class/leds/vibrator/* /sys/bus/spmi/devices/*haptics*/* /mnt/vendor/persist/haptics/*; do
  [ -f "$f" ] && [ -r "$f" ] && echo "  $f=$(head -c 160 "$f" 2>/dev/null | tr '\n' ' ')"
done
echo "--- persist/audio & cs35l43 固件 ---"
ls -la /mnt/vendor/persist/audio/ /mnt/vendor/persist/haptics/ /vendor/firmware/*cs35* /odm/firmware/*cs35* 2>/dev/null
for f in /mnt/vendor/persist/audio/*cal* /mnt/vendor/persist/audio/*.txt /mnt/vendor/persist/audio/*.bin; do
  if [ -f "$f" ] && [ -r "$f" ]; then
    echo ">>> AUDIO CAL: $f ($(wc -c < "$f") B)"
    od -tx1 -An -N 128 "$f" 2>/dev/null | head -n 12
  fi
done

echo ""
echo "================ 7. 原厂 POST_BOOT / POWERHINT / PERF / THERMAL / WIFI ================"
ls -lh /vendor/bin/init.kernel.post_boot* /vendor/etc/thermal* /odm/etc/thermal* /vendor/etc/perf/* /vendor/etc/wifi/WCNSS_qcom_cfg.ini 2>/dev/null
for f in /vendor/bin/init.kernel.post_boot.sh /vendor/bin/init.kernel.post_boot-sun.sh /vendor/bin/init.kernel.post_boot-sun_default_6_2.sh /vendor/etc/init/hw/init.qcom.post_boot.sh /vendor/etc/wifi/WCNSS_qcom_cfg.ini /vendor/etc/powerhint.json /vendor/etc/perf/perfconfigstore.xml; do
  if [ -r "$f" ]; then
    echo ">>> FILE: $f ($(wc -c < "$f") B)"
    head -c 32000 "$f"
    echo ""
  fi
done
for f in /vendor/etc/thermal_info_config*.json /vendor/etc/thermal-engine*.conf /odm/etc/thermal*.conf; do
  if [ -r "$f" ]; then
    echo ">>> THERMAL FILE: $f ($(wc -c < "$f") B)"
    head -c 12000 "$f"
    echo ""
  fi
done

echo ""
echo "================ 8. 原厂刚刚打通电话的 RADIO/IMS 关键日志 (严格脱敏) ================"
logcat -b radio -d 2>/dev/null | grep -iE 'INVITE|QCRIL_IMS|ims_rtp|IMS_CALL|ORIGINATE|DIAL|ANSWER|ALERTING|ACTIVE|480|180|183|200 OK|codec|EVS|AMR|mbn|DCM|VOPS|ImsCall|CallSession' | tail -n 200 | sed -E 's/[0-9]{7,}/<REDACTED>/g'

echo ""
echo "================ 9. 拷贝主摄 50MP 原厂色彩文件 (ovx8000_tuned.bin) ================"
if [ -r /odm/lib64/camera/com.qti.tuned.bixi_sunny_ovx8000_wide_i.bin ]; then
  cp /odm/lib64/camera/com.qti.tuned.bixi_sunny_ovx8000_wide_i.bin /sdcard/Download/ovx8000_tuned.bin
  echo "OK: copied ovx8000_tuned.bin"
else
  echo "MISS: ovx8000_tuned.bin"
fi
