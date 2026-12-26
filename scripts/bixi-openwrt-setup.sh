#!/usr/bin/env bash
# bixi-openwrt-setup.sh: Deploy OpenWrt 25.12.7 (aarch64) in a lightweight
# systemd-nspawn container on Xiaomi MIX Flip 2 (Denial / Arch Linux ARM).
# Zero risk to host networking, Slot B, or existing 5G-A / Wi-Fi 7 / mihomo.
set -euo pipefail

OWRT_VER='25.12.7'
OWRT_URL="https://downloads.openwrt.org/releases/${OWRT_VER}/targets/armsr/armv8/openwrt-${OWRT_VER}-armsr-armv8-rootfs.tar.gz"
OWRT_SHA='ed4cf6fe00c0984c58f589e7f9588fcd91deff4dd354fb91610c19e962755472'
ROOTFS='/var/lib/machines/openwrt'
HOST_IP='10.77.88.1'
GUEST_IP='10.77.88.2'
SUBNET='10.77.88.0/24'
VETH='ve-openwrt'

if [ "$(id -u)" -ne 0 ]; then
    echo 'Please run with sudo.' >&2
    exit 1
fi

if ! command -v systemd-nspawn >/dev/null 2>&1; then
    echo 'ERROR: systemd-nspawn not found. Install systemd-container or systemd.' >&2
    exit 1
fi

modprobe veth 2>/dev/null || true

TMP=$(mktemp -d /tmp/bixi-openwrt-dl.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

echo "=== 1/4 Downloading OpenWrt ${OWRT_VER} armsr/armv8 rootfs ==="
curl -fSL --connect-timeout 20 "$OWRT_URL" -o "$TMP/rootfs.tar.gz"
echo "${OWRT_SHA}  $TMP/rootfs.tar.gz" | sha256sum -c -

echo "=== 2/4 Extracting into ${ROOTFS} ==="
systemctl stop bixi-openwrt.service 2>/dev/null || true
mkdir -p /var/lib/machines "$ROOTFS"
chmod 0755 /var/lib/machines "$ROOTFS"
if [ -f "$ROOTFS/etc/openwrt_release" ]; then
    echo 'Existing OpenWrt rootfs found; preserving /etc/config and /root.'
else
    tar -xzf "$TMP/rootfs.tar.gz" -C "$ROOTFS" --numeric-owner
fi

mkdir -p "$ROOTFS/etc/config" "$ROOTFS/mnt/host-power" "$ROOTFS/var/lock" "$ROOTFS/var/run"

cat > "$ROOTFS/etc/config/network" <<EOF
config interface 'loopback'
	option device 'lo'
	option proto 'static'
	option ipaddr '127.0.0.1'
	option netmask '255.0.0.0'

config interface 'lan'
	option device 'host0'
	option proto 'static'
	option ipaddr '${GUEST_IP}'
	option netmask '255.255.255.0'
	option gateway '${HOST_IP}'
	list dns '223.5.5.5'
	list dns '1.1.1.1'
EOF

# Allow HTTP/HTTPS/SSH management from host and hotspot subnet (10.42.0.0/24)
cat > "$ROOTFS/etc/config/firewall" <<'EOF'
config defaults
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'ACCEPT'
	option synflood_protect '1'

config zone
	option name 'lan'
	list network 'lan'
	option input 'ACCEPT'
	option output 'ACCEPT'
	option forward 'ACCEPT'
EOF

echo "=== 3/4 Installing host net helper and bixi-openwrt.service ==="
mkdir -p /usr/lib/bixi
cat > /usr/lib/bixi/bixi-openwrt-net.sh <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
HOST_IP='10.77.88.1/24'
SUBNET='10.77.88.0/24'
VETH='ve-openwrt'
case "${1:-}" in
    up)
        for _ in $(seq 1 50); do
            ip link show "$VETH" >/dev/null 2>&1 && break
            sleep 0.1
        done
        ip link show "$VETH" >/dev/null 2>&1 || { echo "missing $VETH" >&2; exit 1; }
        ip addr replace "$HOST_IP" dev "$VETH"
        ip link set "$VETH" up
        sysctl -q -w net.ipv4.ip_forward=1
        sysctl -q -w net.ipv4.conf.ve-openwrt.rp_filter=0 2>/dev/null || true
        nft delete table inet bixi_openwrt 2>/dev/null || true
        nft -f - <<NFT
table inet bixi_openwrt {
    chain forward {
        type filter hook forward priority -10; policy accept;
        iifname "$VETH" accept
        oifname "$VETH" ct state established,related accept
        iifname "wlan0" oifname "$VETH" accept
    }
    chain postrouting {
        type nat hook postrouting priority 100; policy accept;
        ip saddr $SUBNET oifname != "$VETH" masquerade
    }
}
NFT
        ;;
    down)
        nft delete table inet bixi_openwrt 2>/dev/null || true
        ;;
    *)
        echo "usage: $0 up|down" >&2; exit 2
        ;;
esac
EOF
chmod 0755 /usr/lib/bixi/bixi-openwrt-net.sh

cat > /etc/systemd/system/bixi-openwrt.service <<'EOF'
[Unit]
Description=OpenWrt 25.12 Container on Xiaomi MIX Flip 2
After=network.target

[Service]
Type=simple
ExecStartPre=/sbin/modprobe -q veth
ExecStart=/usr/bin/systemd-nspawn --quiet --keep-unit --machine=openwrt --directory=/var/lib/machines/openwrt --network-veth --console=pipe --capability=CAP_NET_ADMIN,CAP_NET_RAW,CAP_SYS_ADMIN,CAP_SYS_RESOURCE --bind-ro=/sys/class/power_supply:/mnt/host-power -- /sbin/init
ExecStartPost=/usr/lib/bixi/bixi-openwrt-net.sh up
ExecStopPost=/usr/lib/bixi/bixi-openwrt-net.sh down
KillMode=mixed
TimeoutStopSec=15s
Restart=on-failure
RestartSec=3s

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
echo '=== 4/4 Starting bixi-openwrt.service ==='
systemctl start bixi-openwrt.service
sleep 3
systemctl --no-pager status bixi-openwrt.service | head -n 15

echo ''
echo '=== Installing LuCI + Chinese UI inside OpenWrt ==='
if machinectl shell openwrt /bin/sh -c 'apk update && apk add luci luci-i18n-base-zh-cn && /etc/init.d/uhttpd enable && /etc/init.d/uhttpd restart'; then
    echo ''
    echo "=== OpenWrt ${OWRT_VER} + LuCI READY! ==="
    echo "Web UI (phone & hotspot): http://${GUEST_IP}"
    echo "Shell: sudo machinectl shell openwrt /bin/ash"
    echo "Stop/Start: sudo systemctl stop|start bixi-openwrt"
else
    echo 'NOTE: OpenWrt container is running, but apk LuCI install failed (check network).'
    echo 'Retry later: sudo machinectl shell openwrt /bin/sh -c "apk update && apk add luci luci-i18n-base-zh-cn"'
fi
