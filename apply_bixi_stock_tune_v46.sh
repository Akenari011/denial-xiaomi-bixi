#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) Slot-A 全量原厂融合调优部署脚本 (v4.6)
# 完整包含：steinerd_v5 (动态内屏漏光扣除+展开室内外屏零干扰) + braun_v44 (预览2x2光聚合+3x3双边降噪) + OVX8000真实1/256增益
#          三摄原厂5段CCM/暗角 + VoLTE voice.bin/UCM2 + 双屏逐台ICC + PMIH0108马达8波形 + CPU/UFS/THP调优
# 绝对红线: 仅作用于 Slot-A Linux 系统，绝不触碰任何 Slot-B (_b) 分区，绝不触碰 HiFi.conf。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
STEINERD_SHA="133d5039e30a76a33611dfe16c1f5fa1fed528b23d4b10227856df9c242ace19"
BRAUN_SHA="cdbf38e93c0176dbe08a694814f1fce11a83b7e78f75dacde037bc8f7a31fb8d"
CAM_TAR_SHA="90592524fb057ca491ecf4002af7f987052f6490a965a893da61b8fb07b0ee2d"
V41_TAR_SHA="29ad57277fd8cfb348772647f96215fc019ceababb2a634148eb02adafaea0bc"

TS="$(date +%Y%m%d_%H%M%S)"
BK="/var/backups/bixi_stock_tune_v46_${TS}"
TMP="$(mktemp -d /tmp/bixi-tune-v46.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$BK"

dl_verify() {
  local name="$1"
  local url="$2"
  local want="$3"
  local dst="$TMP/$name"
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

echo "==> 1. 下载并校验 v4.6 全量用户态组件 (steinerd_v5 + braun_v44 + 三摄真实增益/CCM + VoLTE + ICC + 马达)"
dl_verify "steinerd_v5" "${BASE_URL}/steinerd_v5" "$STEINERD_SHA"
dl_verify "braun_v44" "${BASE_URL}/braun_v44" "$BRAUN_SHA"
dl_verify "bixi_cam_toml_v44.tar.gz" "${BASE_URL}/bixi_cam_toml_v44.tar.gz" "$CAM_TAR_SHA"
dl_verify "bixi_v41_volte_disp_haptics.tar.gz" "${BASE_URL}/bixi_v41_volte_disp_haptics.tar.gz" "$V41_TAR_SHA"

echo "==> 2. 原子更新 steinerd_v5 与 braun_v44 (低噪预览 ISP)"
if [ -f /usr/bin/steinerd ]; then
  cp -a /usr/bin/steinerd "$BK/steinerd.bak"
fi
install -m 0755 "$TMP/steinerd_v5" /usr/bin/.steinerd.v46.tmp
mv -f /usr/bin/.steinerd.v46.tmp /usr/bin/steinerd
systemctl restart steinerd.service
sleep 1
echo "  [OK] steinerd 状态: $(systemctl is-active steinerd.service)"

systemctl stop braun.service 2>/dev/null || true
if [ -f /usr/bin/braun ]; then
  cp -a /usr/bin/braun "$BK/braun.bak"
fi
install -m 0755 "$TMP/braun_v44" /usr/bin/.braun.v44.tmp
mv -f /usr/bin/.braun.v44.tmp /usr/bin/braun

echo "==> 3. 部署三摄小米原厂 5 段 CCM + 17x13 黄金暗角校正 + 真实 1/256 模拟增益配置"
tar -xzf "$TMP/bixi_cam_toml_v44.tar.gz" -C "$TMP"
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
systemctl restart braun.service 2>/dev/null || true
echo "  [OK] /usr/bin/braun、/etc/braun/ 与 /usr/share/braun/sensors/ 已就位"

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
  echo "  [OK] 已将内外屏出厂 ICC 绑定写入 $SETTINGS_JSON"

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
if systemctl list-unit-files hapticd.service >/dev/null 2>&1; then
  systemctl restart hapticd.service || true
fi

echo "==> 7. 写入原厂 CPU 调度 / 内存水位 / UFS 4.0 / THP=never / 大小核隔离"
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

cat > /etc/udev/rules.d/90-bixi-ufs-stock.rules <<'EOF'
# Xiaomi MIX Flip 2 (bixi) stock UFS 4.0 5ms Hibern8 & block queue tuning
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="auto_hibern8", ATTR{auto_hibern8}="5000"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="clkgate_enable", ATTR{clkgate_enable}="1"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="rpm_lvl", ATTR{rpm_lvl}="3"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="*ufs*", TEST=="spm_lvl", ATTR{spm_lvl}="3"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ATTR{queue/read_ahead_kb}="512", ATTR{queue/nr_requests}="126", ATTR{queue/add_random}="0", ATTR{queue/rq_affinity}="1"
EOF

cat > /etc/tmpfiles.d/90-bixi-stock-mm.conf <<'EOF'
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
  fi
done
if systemctl cat denial.service >/dev/null 2>&1; then
  mkdir -p /etc/systemd/system/denial.service.d
  cat > /etc/systemd/system/denial.service.d/10-bixi-cpuset.conf <<'EOF'
[Service]
CPUWeight=200
EOF
fi
if systemctl list-unit-files bixi-sync-loop.service >/dev/null 2>&1; then
  systemctl disable --now bixi-sync-loop.service >/dev/null 2>&1 || true
fi
systemctl daemon-reload
echo "=== bixi-stock-tune-v4.4 用户态部署完成！(备份目录: $BK) ==="
