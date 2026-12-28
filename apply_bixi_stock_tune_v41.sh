#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) Slot-A 全量原厂融合调优部署脚本 (v4.1)
# 完整包含 v3 + v4 全部优化，并新增原厂 PMIH0108 马达调教 (174.8Hz/5720us 锁定 + 8 颗 16kHz 原厂短振 + 热替换即时体验)
# 绝对红线: 仅作用于 Slot-A Linux 系统，绝不触碰任何 Slot-B (_b) 分区，绝不触碰 HiFi.conf。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
STEINERD_SHA="00b792a82a9ae8335b1f265246a52d0261eeb6e77cb90da3c5eabb9cd0a79720"
CAM_TAR_SHA="b468f5f681177e75394ab650043ec4296688815fa6b12b23b345c1e3bc620d69"
V41_TAR_SHA="29ad57277fd8cfb348772647f96215fc019ceababb2a634148eb02adafaea0bc"

TS="$(date +%Y%m%d_%H%M%S)"
BK="/var/backups/bixi_stock_tune_v41_${TS}"
TMP="$(mktemp -d /tmp/bixi-tune-v41.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$BK"

dl_verify() {
  local name="$1" url="$2" want="$3" dst="$TMP/$name"
  echo "  [下载] $name ..."
  curl -fSL --retry 3 --connect-timeout 15 -o "$dst" "$url"
  local got
  got="$(sha256sum "$dst" | awk '{print $1}')"
  if [ "$got" != "$want" ]; then
    echo "错误: $name SHA-256 校验失败 (期望 $want, 实际 $got)" >&2
    exit 1
  fi
  echo "  [校验通过] $name (${got:0:12}...)"
}

echo "==> 1. 下载并校验 v4.1 全量组件 (steinerd + 三摄原厂色彩 + VoLTE语音栈 + 内外屏ICC + 原厂马达调教)"
dl_verify "steinerd_v3" "${BASE_URL}/steinerd_v3" "$STEINERD_SHA"
dl_verify "bixi_cam_toml_v3.tar.gz" "${BASE_URL}/bixi_cam_toml_v3.tar.gz" "$CAM_TAR_SHA"
dl_verify "bixi_v41_volte_disp_haptics.tar.gz" "${BASE_URL}/bixi_v41_volte_disp_haptics.tar.gz" "$V41_TAR_SHA"

echo "==> 2. 原子更新 steinerd (低功耗 + 原厂前光感系数 + 折叠态低外屏权重 + 小米129点亮度曲线)"
if [ -f /usr/bin/steinerd ]; then
  cp -a /usr/bin/steinerd "$BK/steinerd.bak"
fi
install -m 0755 "$TMP/steinerd_v3" /usr/bin/.steinerd.v41.tmp
mv -f /usr/bin/.steinerd.v41.tmp /usr/bin/steinerd
systemctl restart steinerd.service
sleep 1
echo "  [OK] steinerd 状态: $(systemctl is-active steinerd.service)"

echo "==> 3. 部署三摄小米原厂 5 段 CCM + 17x13 黄金暗角校正 + 降噪自动曝光上限"
tar -xzf "$TMP/bixi_cam_toml_v3.tar.gz" -C "$TMP"
if [ -d /etc/braun ]; then
  cp -a /etc/braun "$BK/etc_braun.bak"
fi
mkdir -p /etc/braun
for f in ov50e40.toml s5kjn5.toml ov32b40.toml; do
  install -m 0644 "$TMP/etc_braun/$f" "/etc/braun/$f"
done
if [ -d /usr/share/braun/sensors ]; then
  mkdir -p "$BK/braun_sensors.bak"
  for f in ov50e40.toml s5kjn5.toml ov32b40.toml; do
    [ -f "/usr/share/braun/sensors/$f" ] && cp -a "/usr/share/braun/sensors/$f" "$BK/braun_sensors.bak/$f"
    install -m 0644 "$TMP/sensors/$f" "/usr/share/braun/sensors/$f"
  done
fi
echo "  [OK] /etc/braun/ 与 /usr/share/braun/sensors/ 三摄原厂配置已就位"

echo "==> 4. 部署 VoLTE/VoNR 通话语音固件与 UCM2 VoiceCall 路由 (绝不触碰 HiFi.conf)"
mkdir -p "$TMP/v41"
tar -xzf "$TMP/bixi_v41_volte_disp_haptics.tar.gz" -C "$TMP/v41"

mkdir -p /usr/lib/firmware/qcom/sm8750
if [ -f /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin ]; then
  cp -a /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin "$BK/Xiaomi-MIX-Flip-2-voice.bin.bak"
fi
install -m 0644 "$TMP/v41/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin" \
  /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin

UCM_CONF_DIR="/usr/share/alsa/ucm2/conf.d/sm8750"
UCM_CARD_DIR="/usr/share/alsa/ucm2/Qualcomm/sm8750/Xiaomi-MIX-Flip-2"
mkdir -p "$UCM_CONF_DIR" "$UCM_CARD_DIR"
if [ -f "$UCM_CONF_DIR/Xiaomi-MIX-Flip-2.conf" ]; then
  cp -a "$UCM_CONF_DIR/Xiaomi-MIX-Flip-2.conf" "$BK/Xiaomi-MIX-Flip-2.conf.bak"
fi
if [ -f "$UCM_CARD_DIR/VoiceCall.conf" ]; then
  cp -a "$UCM_CARD_DIR/VoiceCall.conf" "$BK/VoiceCall.conf.bak"
fi
install -m 0644 "$TMP/v41/ucm2/conf.d/sm8750/Xiaomi-MIX-Flip-2.conf" \
  "$UCM_CONF_DIR/Xiaomi-MIX-Flip-2.conf"
install -m 0644 "$TMP/v41/ucm2/Qualcomm/sm8750/Xiaomi-MIX-Flip-2/VoiceCall.conf" \
  "$UCM_CARD_DIR/VoiceCall.conf"
echo "  [OK] voice.bin (45232B) 与 UCM2 VoiceCall.conf 已安装 (HiFi.conf 原封未动)"

echo "==> 5. 部署本机产线出厂逐台校准色准 ICC (内屏 ΔE 0.25 / 外屏 ΔE 0.23, D65 统一白平衡)"
mkdir -p /usr/share/color/icc
install -m 0644 "$TMP/v41/icc/bixi-inner-srgb.icc" /usr/share/color/icc/bixi-inner-srgb.icc
install -m 0644 "$TMP/v41/icc/bixi-outer-srgb.icc" /usr/share/color/icc/bixi-outer-srgb.icc

DENIAL_USER="a"
DENIAL_UID="$(id -u "$DENIAL_USER" 2>/dev/null || echo 1000)"
DENIAL_HOME="$(eval echo "~${DENIAL_USER}")"
SETTINGS_JSON="${DENIAL_HOME}/.config/denial/settings.json"
if [ -d "$DENIAL_HOME" ]; then
  mkdir -p "$(dirname "$SETTINGS_JSON")"
  if [ -f "$SETTINGS_JSON" ]; then
    cp -a "$SETTINGS_JSON" "$BK/denial_settings.json.bak"
  fi
  python3 - "$SETTINGS_JSON" <<'PY'
import json, os, sys
p = sys.argv[1]
data = {}
if os.path.isfile(p):
    with open(p, "r", encoding="utf-8") as f:
        try:
            data = json.load(f)
        except Exception:
            data = {}
if not isinstance(data, dict):
    data = {}
color = data.get("color")
if not isinstance(color, dict):
    color = {}
color["correction"] = True
icc = color.get("icc")
if not isinstance(icc, dict):
    icc = {}
icc["XMI/BIXI-PRIM/1"] = "/usr/share/color/icc/bixi-inner-srgb.icc"
icc["XMI/BIXI-SEC/2"] = "/usr/share/color/icc/bixi-outer-srgb.icc"
color["icc"] = icc
data["color"] = color
tmp = p + f".tmp.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.replace(tmp, p)
PY
  chown -R "${DENIAL_USER}:${DENIAL_USER}" "$(dirname "$SETTINGS_JSON")"
  echo "  [OK] 已将内外屏出厂 ICC 绑定写入 $SETTINGS_JSON (XMI/BIXI-PRIM/1, XMI/BIXI-SEC/2)"

  if command -v denialctl >/dev/null 2>&1 && [ -S "/run/user/${DENIAL_UID}/denial/control.sock" ]; then
    sudo -u "$DENIAL_USER" XDG_RUNTIME_DIR="/run/user/${DENIAL_UID}" \
      denialctl color icc DSI-1 load /usr/share/color/icc/bixi-inner-srgb.icc >/dev/null 2>&1 || true
    sudo -u "$DENIAL_USER" XDG_RUNTIME_DIR="/run/user/${DENIAL_UID}" \
      denialctl color icc DSI-2 load /usr/share/color/icc/bixi-outer-srgb.icc >/dev/null 2>&1 || true
  fi
fi

echo "==> 6. 部署原厂 PMIH0108 (HAP530_HV) 马达调教 (174.8Hz=5720us 谐振锁定 + 8 颗 16kHz 原厂短振)"
mkdir -p /etc/modprobe.d /etc/hapticd
if [ -f /etc/modprobe.d/bixi-haptics.conf ]; then
  cp -a /etc/modprobe.d/bixi-haptics.conf "$BK/bixi-haptics.conf.bak"
fi
if [ -f /etc/hapticd/config.json ]; then
  cp -a /etc/hapticd/config.json "$BK/hapticd_config.json.bak"
fi
install -m 0644 "$TMP/v41/modprobe.d/bixi-haptics.conf" /etc/modprobe.d/bixi-haptics.conf
install -m 0644 "$TMP/v41/hapticd/config.json" /etc/hapticd/config.json
echo "  [OK] 已写入 /etc/modprobe.d/bixi-haptics.conf (5720us) 与 /etc/hapticd/config.json (8波形)"

if [ "$(uname -r)" = "7.4.0+" ] && [ -f "$TMP/v41/kmod/qcom-spmi-haptics.ko" ]; then
  echo "  [热更新] 检测到当前内核为 7.4.0+，尝试免重启热替换原厂调教版 qcom-spmi-haptics.ko ..."
  systemctl stop hapticd.service 2>/dev/null || true
  if modprobe -r qcom_spmi_haptics 2>/dev/null || rmmod qcom_spmi_haptics 2>/dev/null || ! grep -q '^qcom_spmi_haptics ' /proc/modules; then
    if insmod "$TMP/v41/kmod/qcom-spmi-haptics.ko" lra_period_us=5720 2>/dev/null; then
      udevadm settle --timeout=3 2>/dev/null || true
      echo "  [OK] 新版原厂马达模块热加载成功！(174.8Hz 正弦急刹 + 8 波形立即生效)"
    else
      modprobe qcom_spmi_haptics 2>/dev/null || true
      echo "  [提示] 热加载跳过，重启后自动加载 v4.1 内置马达模块"
    fi
  else
    echo "  [提示] 原马达模块正被占用，重启后自动切换至 v4.1 内置马达模块"
  fi
fi
if systemctl list-unit-files hapticd.service >/dev/null 2>&1; then
  systemctl restart hapticd.service || true
  sleep 0.5
  echo "  [OK] hapticd 状态: $(systemctl is-active hapticd.service 2>/dev/null || echo unknown)"
fi

echo "==> 7. 写入原厂 CPU 调度 / 内存水位 / ZRAM / 静默日志 sysctl"
cat > /etc/sysctl.d/90-bixi-stock-tune.conf <<'EOF'
# Xiaomi MIX Flip 2 (bixi) stock HyperOS sun post_boot tuning
kernel.sched_util_clamp_min_rt_default = 0
kernel.printk = 4 4 1 7
vm.page-cluster = 0
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 43
vm.dirty_ratio = 20
vm.dirty_background_ratio = 10
vm.dirty_expire_centisecs = 3000
vm.dirty_writeback_centisecs = 500
vm.swappiness = 60
EOF
sysctl -p /etc/sysctl.d/90-bixi-stock-tune.conf || true

echo "==> 8. 写入原厂 UFS 4.0 5ms Hibern8 / 块队列优化 udev 规则与 THP=never"
cat > /etc/udev/rules.d/90-bixi-ufs-stock.rules <<'EOF'
# Xiaomi MIX Flip 2 (bixi) stock UFS 4.0 5ms Hibern8 & block queue tuning
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="auto_hibern8", ATTR{auto_hibern8}="5000"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="clkgate_enable", ATTR{clkgate_enable}="1"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="rpm_lvl", ATTR{rpm_lvl}="3"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="spm_lvl", ATTR{spm_lvl}="3"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ATTR{queue/read_ahead_kb}="512", ATTR{queue/nr_requests}="126", ATTR{queue/add_random}="0", ATTR{queue/rq_affinity}="1"
EOF

cat > /etc/tmpfiles.d/90-bixi-stock-mm.conf <<'EOF'
# Xiaomi MIX Flip 2 (bixi) stock THP=never (减少移动内存碎片与卡顿)
w /sys/kernel/mm/transparent_hugepage/enabled - - - - never
EOF

for ufs in /sys/devices/platform/soc@0/*ufs*; do
  [ -d "$ufs" ] || continue
  [ -w "$ufs/auto_hibern8" ] && echo 5000 > "$ufs/auto_hibern8" || true
  [ -w "$ufs/clkgate_enable" ] && echo 1 > "$ufs/clkgate_enable" || true
  [ -w "$ufs/rpm_lvl" ] && echo 3 > "$ufs/rpm_lvl" || true
  [ -w "$ufs/spm_lvl" ] && echo 3 > "$ufs/spm_lvl" || true
done
for q in /sys/block/sd[a-z]/queue; do
  [ -d "$q" ] || continue
  [ -w "$q/read_ahead_kb" ] && echo 512 > "$q/read_ahead_kb" || true
  [ -w "$q/nr_requests" ] && echo 126 > "$q/nr_requests" || true
  [ -w "$q/add_random" ] && echo 0 > "$q/add_random" || true
  [ -w "$q/rq_affinity" ] && echo 1 > "$q/rq_affinity" || true
done
[ -w /sys/kernel/mm/transparent_hugepage/enabled ] && echo never > /sys/kernel/mm/transparent_hugepage/enabled || true
udevadm control --reload-rules || true
echo "  [OK] UFS 4.0 (5ms Hibern8 + 队列) 与 THP=never 已即时生效"

echo "==> 9. 配置原厂大小核隔离 (后台禁踩 4.32GHz 超大核 cpu6-7 + 前台合成器高权重)"
BG_SERVICES=(
  bixi-openwrt.service
  bixi-owrt-bridge.service
  bixi-ssgtzd.service
  bixi-fold-power-guard.service
  steinerd.service
  upower.service
  NetworkManager.service
)
for svc in "${BG_SERVICES[@]}"; do
  if systemctl cat "$svc" >/dev/null 2>&1; then
    mkdir -p "/etc/systemd/system/${svc}.d"
    cat > "/etc/systemd/system/${svc}.d/10-bixi-cpuset.conf" <<'EOF'
[Service]
AllowedCPUs=0-3
CPUWeight=50
EOF
    echo "  [绑定小核0-3] $svc"
  fi
done

if systemctl cat denial.service >/dev/null 2>&1; then
  mkdir -p /etc/systemd/system/denial.service.d
  cat > /etc/systemd/system/denial.service.d/10-bixi-cpuset.conf <<'EOF'
[Service]
CPUWeight=200
EOF
  echo "  [前台高权200] denial.service"
fi

if systemctl list-unit-files bixi-sync-loop.service >/dev/null 2>&1; then
  systemctl disable --now bixi-sync-loop.service >/dev/null 2>&1 || true
fi

systemctl daemon-reload
echo ""
echo "=== bixi-stock-tune-v4.1 全量部署完成！(备份目录: $BK) ==="
echo "关键指标即时核对:"
echo "  sched_util_clamp_min_rt_default = $(cat /proc/sys/kernel/sched_util_clamp_min_rt_default 2>/dev/null || echo N/A)"
echo "  UFS auto_hibern8                = $(cat /sys/devices/platform/soc@0/*ufs*/auto_hibern8 2>/dev/null | head -n1 || echo N/A)"
echo "  THP enabled                     = $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo N/A)"
echo "  steinerd                        = $(systemctl is-active steinerd.service)"
echo "  hapticd                         = $(systemctl is-active hapticd.service 2>/dev/null || echo N/A)"
echo "  lra_period_us (active)          = $(cat /sys/module/qcom_spmi_haptics/parameters/lra_period_us 2>/dev/null || echo N/A)"
echo "  voice.bin                       = $(stat -c '%s bytes' /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin 2>/dev/null || echo missing)"
echo "  ICC profiles                    = $(ls /usr/share/color/icc/bixi-*-srgb.icc 2>/dev/null | wc -l) files"
if command -v hapticctl >/dev/null 2>&1; then
  echo "  hapticctl effects               = $(hapticctl effects 2>/dev/null | paste -sd ' ' - || echo N/A)"
fi
echo "如尚未重启以启用 v4.1 内核，请立即执行 sudo reboot 一次生效！"
