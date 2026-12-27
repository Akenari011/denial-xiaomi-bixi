#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) Slot-A 全量原厂融合调优部署脚本 (v4)
# 完整包含 v3 全部优化 + v4 VoLTE 语音栈 (voice.bin + VoiceCall.conf) + 内外屏单机产线出厂色准 ICC
# 绝对红线: 仅作用于 Slot-A Linux 系统，绝不触碰任何 Slot-B (_b) 分区，绝不触碰 HiFi.conf。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
STEINERD_SHA="00b792a82a9ae8335b1f265246a52d0261eeb6e77cb90da3c5eabb9cd0a79720"
CAM_TAR_SHA="b468f5f681177e75394ab650043ec4296688815fa6b12b23b345c1e3bc620d69"
V4_TAR_SHA="f6dae6669d225a54eacf9ed4546d9a5c32273d4c07dd6e81d94c35933457f203"

TS="$(date +%Y%m%d_%H%M%S)"
BK="/var/backups/bixi_stock_tune_v4_${TS}"
TMP="$(mktemp -d /tmp/bixi-tune-v4.XXXXXX)"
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

echo "==> 1. 下载并校验 v4 全量组件 (steinerd + 三摄原厂色彩 + VoLTE语音栈 + 内外屏原厂ICC)"
dl_verify "steinerd_v3" "${BASE_URL}/steinerd_v3" "$STEINERD_SHA"
dl_verify "bixi_cam_toml_v3.tar.gz" "${BASE_URL}/bixi_cam_toml_v3.tar.gz" "$CAM_TAR_SHA"
dl_verify "bixi_v4_volte_disp.tar.gz" "${BASE_URL}/bixi_v4_volte_disp.tar.gz" "$V4_TAR_SHA"

echo "==> 2. 原子更新 steinerd (低功耗 + 原厂前光感系数 + 折叠态低外屏权重 + 小米129点亮度曲线)"
if [ -f /usr/bin/steinerd ]; then
  cp -a /usr/bin/steinerd "$BK/steinerd.bak"
fi
install -m 0755 "$TMP/steinerd_v3" /usr/bin/.steinerd.v4.tmp
mv -f /usr/bin/.steinerd.v4.tmp /usr/bin/steinerd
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
mkdir -p "$TMP/v4"
tar -xzf "$TMP/bixi_v4_volte_disp.tar.gz" -C "$TMP/v4"

# 双保险写入 /usr/lib/firmware (tail.erofs 内亦已同步内嵌完全相同的 voice.bin)
mkdir -p /usr/lib/firmware/qcom/sm8750
if [ -f /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin ]; then
  cp -a /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin "$BK/Xiaomi-MIX-Flip-2-voice.bin.bak"
fi
install -m 0644 "$TMP/v4/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin" \
  /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin

# 安装 UCM2 conf.d 入口与 VoiceCall.conf (严格不触碰 HiFi.conf)
UCM_CONF_DIR="/usr/share/alsa/ucm2/conf.d/sm8750"
UCM_CARD_DIR="/usr/share/alsa/ucm2/Qualcomm/sm8750/Xiaomi-MIX-Flip-2"
mkdir -p "$UCM_CONF_DIR" "$UCM_CARD_DIR"
if [ -f "$UCM_CONF_DIR/Xiaomi-MIX-Flip-2.conf" ]; then
  cp -a "$UCM_CONF_DIR/Xiaomi-MIX-Flip-2.conf" "$BK/Xiaomi-MIX-Flip-2.conf.bak"
fi
if [ -f "$UCM_CARD_DIR/VoiceCall.conf" ]; then
  cp -a "$UCM_CARD_DIR/VoiceCall.conf" "$BK/VoiceCall.conf.bak"
fi
install -m 0644 "$TMP/v4/ucm2/conf.d/sm8750/Xiaomi-MIX-Flip-2.conf" \
  "$UCM_CONF_DIR/Xiaomi-MIX-Flip-2.conf"
install -m 0644 "$TMP/v4/ucm2/Qualcomm/sm8750/Xiaomi-MIX-Flip-2/VoiceCall.conf" \
  "$UCM_CARD_DIR/VoiceCall.conf"
echo "  [OK] voice.bin (45232B) 与 UCM2 VoiceCall.conf 已安装 (HiFi.conf 原封未动)"

echo "==> 5. 部署本机产线出厂逐台校准色准 ICC (内屏 ΔE 0.25 / 外屏 ΔE 0.23, D65 统一白平衡)"
mkdir -p /usr/share/color/icc
install -m 0644 "$TMP/v4/icc/bixi-inner-srgb.icc" /usr/share/color/icc/bixi-inner-srgb.icc
install -m 0644 "$TMP/v4/icc/bixi-outer-srgb.icc" /usr/share/color/icc/bixi-outer-srgb.icc

# 安全写入 Denial 用户 settings.json (重启进 v4 内核后首帧自动生效，不影响其他任何设置)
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

  # 若当前已在 v4 内核且桌面在线，顺手热加载立即生效
  if command -v denialctl >/dev/null 2>&1 && [ -S "/run/user/${DENIAL_UID}/denial/control.sock" ]; then
    sudo -u "$DENIAL_USER" XDG_RUNTIME_DIR="/run/user/${DENIAL_UID}" \
      denialctl color icc DSI-1 load /usr/share/color/icc/bixi-inner-srgb.icc >/dev/null 2>&1 || true
    sudo -u "$DENIAL_USER" XDG_RUNTIME_DIR="/run/user/${DENIAL_UID}" \
      denialctl color icc DSI-2 load /usr/share/color/icc/bixi-outer-srgb.icc >/dev/null 2>&1 || true
  fi
fi

echo "==> 6. 写入原厂 CPU 调度 / 内存水位 / ZRAM / 静默日志 sysctl"
cat > /etc/sysctl.d/90-bixi-stock-tune.conf <<'EOF'
# Xiaomi MIX Flip 2 (bixi) stock HyperOS sun post_boot tuning
# 关闭 Linux 默认 1024 RT 满频 boost，防止音频/触摸线程把 CPU 顶到最高频
kernel.sched_util_clamp_min_rt_default = 0
# 降低串口/控制台冗余日志开销
kernel.printk = 4 4 1 7
# 原厂 ZRAM / VM 回收水位优化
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

echo "==> 7. 写入原厂 UFS 4.0 5ms Hibern8 / 块队列优化 udev 规则与 THP=never"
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

echo "==> 8. 配置原厂大小核隔离 (后台禁踩 4.32GHz 超大核 cpu6-7 + 前台合成器高权重)"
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
echo "=== bixi-stock-tune-v4 全量部署完成！(备份目录: $BK) ==="
echo "关键指标即时核对:"
echo "  sched_util_clamp_min_rt_default = $(cat /proc/sys/kernel/sched_util_clamp_min_rt_default 2>/dev/null || echo N/A)"
echo "  UFS auto_hibern8                = $(cat /sys/devices/platform/soc@0/*ufs*/auto_hibern8 2>/dev/null | head -n1 || echo N/A)"
echo "  THP enabled                     = $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo N/A)"
echo "  steinerd                        = $(systemctl is-active steinerd.service)"
echo "  voice.bin                       = $(stat -c '%s bytes' /usr/lib/firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin 2>/dev/null || echo missing)"
echo "  ICC profiles                    = $(ls /usr/share/color/icc/bixi-*-srgb.icc 2>/dev/null | wc -l) files"
echo "如尚未重启以启用 v4 内核，请立即执行 sudo reboot 一次生效！"
