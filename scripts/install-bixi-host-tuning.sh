#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
# One-click host persistence installer for Xiaomi MIX Flip 2 (bixi):
#   1. Cover display auto-wakeup + Goodix cover touch WL_OUTPUT=DSI-2 + Oryon 384MHz idle cpufreq
#   2. Droidloom Android container keep-frozen (cached_apps_freezer=enabled) without background app killing
#   3. Wi-Fi 7 hotspot 80/160 MHz + 1MB A-MPDU + 6-core Oryon RPS/BBR + mihomo mixed stack
#   4. OpenWrt LuCI hotspot LAN access (http://10.42.0.1)
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "Run as root: sudo $0" >&2; exit 1; }
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

install -Dm0755 "${SCRIPT_DIR}/bixi-fold-power-guard.py" /usr/local/bin/bixi-fold-power-guard.py
install -Dm0755 "${SCRIPT_DIR}/bixi-hotspot-ctl" /usr/lib/bixi/bixi-hotspot-ctl

mkdir -p /etc/udev/rules.d /etc/systemd/logind.conf.d /etc/sysctl.d /etc/conf.d /etc/default

cat > /etc/udev/rules.d/99-bixi-dual-display.rules <<'EOF'
ACTION=="add|change", SUBSYSTEM=="input", ATTRS{name}=="Xiaomi MIX Flip 2 Hinge Lid", ENV{ID_INPUT_SWITCH}="1"
ACTION=="add|change", SUBSYSTEM=="input", ATTRS{name}=="bixi hinge lid", ENV{ID_INPUT_SWITCH}="1"
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="synaptics_tcm_touch", ENV{WL_OUTPUT}="DSI-1"
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="Goodix Berlin Capacitive TouchScreen", ENV{WL_OUTPUT}="DSI-2"
EOF

cat > /etc/systemd/logind.conf.d/99-bixi-lid.conf <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF

cat > /etc/systemd/system/bixi-fold-power-guard.service <<'EOF'
[Unit]
Description=Xiaomi MIX Flip 2 Hinge Cover Wakeup, Idle Cpufreq & Droidloom Freeze-Keep Guard
After=network.target qrtr-ns.service

[Service]
Type=simple
ExecStart=/usr/bin/python3 /usr/local/bin/bixi-fold-power-guard.py
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

cat > /etc/sysctl.d/99-bixi-net-accel.conf <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.netdev_max_backlog = 16384
net.core.rmem_max = 33554432
net.core.wmem_max = 33554432
net.ipv4.tcp_rmem = 4096 131072 33554432
net.ipv4.tcp_wmem = 4096 65536 33554432
net.ipv4.ip_forward = 1
EOF

cat > /usr/local/bin/bixi-rps-accel.sh <<'EOF'
#!/bin/sh
echo 32768 > /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null || true
for dev in /sys/class/net/rmnet_ipa* /sys/class/net/rmnet_data* /sys/class/net/wlan* /sys/class/net/ap*; do
    [ -e "$dev" ] || continue
    ifn=$(basename "$dev")
    ethtool -K "$ifn" gro on gso on 2>/dev/null || true
    for q in "$dev"/queues/rx-*; do
        [ -d "$q" ] || continue
        echo 3f > "$q/rps_cpus" 2>/dev/null || true
        echo 4096 > "$q/rps_flow_cnt" 2>/dev/null || true
    done
    for tq in "$dev"/queues/tx-*; do
        [ -d "$tq" ] || continue
        echo 3f > "$tq/xps_cpus" 2>/dev/null || true
    done
done
EOF
chmod 0755 /usr/local/bin/bixi-rps-accel.sh

cat > /etc/udev/rules.d/99-bixi-rps.rules <<'EOF'
SUBSYSTEM=="net", ACTION=="add|change", KERNEL=="rmnet*|wlan*|ap*", RUN+="/usr/local/bin/bixi-rps-accel.sh"
EOF

cat > /etc/sysctl.d/99-bixi-ims.conf <<'EOF'
net.ipv6.conf.rmnet_ims0.disable_ipv6 = 0
net.ipv6.conf.rmnet_ims0.accept_dad = 0
net.ipv6.conf.rmnet_ims0.autoconf = 0
EOF

[ -f /etc/conf.d/wireless-regdom ] || printf 'WIRELESS_REGDOM="CN"\n' > /etc/conf.d/wireless-regdom

if [ ! -f /etc/default/bixi-openwrt ] || ! grep -q '^BIXI_OWRT_LISTEN_LAN=' /etc/default/bixi-openwrt; then
    printf 'BIXI_OWRT_LISTEN_LAN=1\n' >> /etc/default/bixi-openwrt
fi

if [ -f /etc/mihomo/config.yaml ]; then
    sed -i -E 's/(^[[:space:]]*stack:[[:space:]]*)gvisor\b/\1mixed/I; s/(^[[:space:]]*find-process-mode:[[:space:]]*)always\b/\1strict/I' /etc/mihomo/config.yaml
    if ! grep -q 'rmnet_ims0' /etc/mihomo/config.yaml; then
        sed -i '/^[[:space:]]*auto-detect-interface:/a\  exclude-interface:\n    - rmnet_ims0' /etc/mihomo/config.yaml
    fi
fi

udevadm control --reload-rules
udevadm trigger --subsystem-match=input
sysctl --system >/dev/null 2>&1 || true
/usr/local/bin/bixi-rps-accel.sh || true
systemctl daemon-reload
systemctl enable --now bixi-fold-power-guard.service
if [ -r /usr/local/libexec/bixi-owrt-bridge.py ]; then
    /usr/bin/python3 /usr/local/libexec/bixi-owrt-bridge.py --apply-guard >/dev/null 2>&1 || true
    systemctl try-restart --no-block bixi-openwrt.service >/dev/null 2>&1 || true
fi
echo "bixi host tuning installed and active."
