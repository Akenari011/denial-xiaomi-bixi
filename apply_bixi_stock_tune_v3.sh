#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) Slot-A 全量原厂调优部署脚本 (v3)
# 仅作用于 Slot-A Linux 系统，绝不触碰任何 Slot-B (_b) 分区。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
STEINERD_SHA="00b792a82a9ae8335b1f265246a52d0261eeb6e77cb90da3c5eabb9cd0a79720"
CAM_TAR_SHA="b468f5f681177e75394ab650043ec4296688815fa6b12b23b345c1e3bc620d69"

TS="$(date +%Y%m%d_%H%M%S)"
BK="/var/backups/bixi_stock_tune_v3_${TS}"
TMP="$(mktemp -d /tmp/bixi-tune-v3.XXXXXX)"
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

echo "==> 1. 下载并校验 v3 组件 (低外屏权重+原厂亮度曲线 steinerd + 三摄原厂色彩包)"
dl_verify "steinerd_v3" "${BASE_URL}/steinerd_v3" "$STEINERD_SHA"
dl_verify "bixi_cam_toml_v3.tar.gz" "${BASE_URL}/bixi_cam_toml_v3.tar.gz" "$CAM_TAR_SHA"

echo "==> 2. 原子更新 steinerd (低功耗 + 原厂前光感系数 + 折叠态低外屏权重 + 小米129点亮度曲线)"
if [ -f /usr/bin/steinerd ]; then
  cp -a /usr/bin/steinerd "$BK/steinerd.bak"
fi
install -m 0755 "$TMP/steinerd_v3" /usr/bin/.steinerd.v3.tmp
mv -f /usr/bin/.steinerd.v3.tmp /usr/bin/steinerd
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

echo "==> 4. 写入原厂 CPU 调度 / 内存水位 / ZRAM / 静默日志 sysctl"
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

echo "==> 5. 写入原厂 UFS 4.0 5ms Hibern8 / 块队列优化 udev 规则与 THP=never"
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

# 立即对当前运行的 UFS 与 THP 生效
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

echo "==> 6. 配置原厂大小核隔离 (后台禁踩 4.32GHz 超大核 cpu6-7 + 前台合成器高权重)"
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

# 确保旧调试同步服务保持停用
if systemctl list-unit-files bixi-sync-loop.service >/dev/null 2>&1; then
  systemctl disable --now bixi-sync-loop.service >/dev/null 2>&1 || true
fi

systemctl daemon-reload
echo ""
echo "=== bixi-stock-tune-v3 全量原厂调优部署完成！(备份目录: $BK) ==="
echo "关键指标即时核对:"
echo "  sched_util_clamp_min_rt_default = $(cat /proc/sys/kernel/sched_util_clamp_min_rt_default 2>/dev/null || echo N/A)"
echo "  UFS auto_hibern8                = $(cat /sys/devices/platform/soc@0/*ufs*/auto_hibern8 2>/dev/null | head -n1 || echo N/A)"
echo "  THP enabled                     = $(cat /sys/kernel/mm/transparent_hugepage/enabled 2>/dev/null || echo N/A)"
echo "  steinerd                        = $(systemctl is-active steinerd.service)"
echo "如尚未重启以启用 v3 内核，请立即执行 sudo reboot ！"
