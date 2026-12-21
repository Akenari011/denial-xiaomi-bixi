#!/system/bin/sh
set -u
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/usr/local/bin" "$ROOT/etc/systemd/system/multi-user.target.wants"
cat > "$ROOT/usr/local/bin/bixi-wifi-debug.sh" <<'EOF'
#!/bin/sh
mount -t debugfs debugfs /sys/kernel/debug 2>/dev/null || true
log() { echo "bixi-wifi-debug: $*" > /dev/kmsg 2>/dev/null || true; }
log 'start'
log 'gpio:'; cat /sys/kernel/debug/gpio 2>&1 | while read -r l; do log "gpio $l"; done
log 'pwrseq:'; find /sys/kernel/debug/pwrseq -type f 2>/dev/null | while read -r f; do log "pwrseq $f: $(cat "$f" 2>&1 | tr '\n' ' ')"; done
log 'pinmux:'; grep -H 'gpio16\|gpio 16\|pin 16' /sys/kernel/debug/pinctrl/*/pinmux-pins 2>&1 | while read -r l; do log "pinmux $l"; done
log 'pci:'; ls -l /sys/bus/pci/devices/0000:01:00.0/driver 2>&1 | while read -r l; do log "pci $l"; done
for f in power/control current_link_speed current_link_width; do [ -r "/sys/bus/pci/devices/0000:01:00.0/$f" ] && log "pci $f=$(cat "/sys/bus/pci/devices/0000:01:00.0/$f")"; done
log 'net:'; ls /sys/class/net 2>&1 | while read -r l; do log "net $l"; done
log 'done'
EOF
chmod 755 "$ROOT/usr/local/bin/bixi-wifi-debug.sh"
cat > "$ROOT/etc/systemd/system/bixi-wifi-debug.service" <<'EOF'
[Unit]
Description=Log WLAN GPIO/pwrseq/PCIe state for WiFi diagnosis
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/bixi-wifi-debug.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
ln -sfn /etc/systemd/system/bixi-wifi-debug.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-wifi-debug.service"
sync
umount "$ROOT"
echo "WIFI_DEBUG_SERVICE_INSTALLED"
