#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

mkdir -p "$ROOT/usr/local/bin"
cat > "$ROOT/usr/local/bin/bixi-wifi-rebind.sh" <<'EOF'
#!/bin/sh
LOG=/var/log/bixi-wifi-rebind.log
exec >>"$LOG" 2>&1
echo "start $(date)"
echo "bixi-wifi-rebind: start" > /dev/kmsg || true
D=/sys/bus/pci/drivers/ath12k_wifi7_pci
P=0000:01:00.0
echo "driver=$D device=/sys/bus/pci/devices/$P"
ls -l "$D/unbind" "$D/bind" "/sys/bus/pci/devices/$P" 2>&1 || true
if [ -e "$D/unbind" ] && [ -e "/sys/bus/pci/devices/$P" ]; then
  echo "$P" > "$D/unbind" || true
  sleep 2
  echo "$P" > "$D/bind" || true
  sleep 5
  echo "after bind:"
  dmesg | tail -n 80
fi
EOF
chmod 755 "$ROOT/usr/local/bin/bixi-wifi-rebind.sh"
cat > "$ROOT/etc/systemd/system/bixi-wifi-rebind.service" <<'EOF'
[Unit]
Description=Rebind ath12k PCI device after rootfs firmware is available
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sh /usr/local/bin/bixi-wifi-rebind.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
ln -sfn /etc/systemd/system/bixi-wifi-rebind.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-wifi-rebind.service"

mkdir -p "$ROOT/etc/systemd/system"
for T in sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target; do
  ln -sfn /dev/null "$ROOT/etc/systemd/system/$T"
done

echo 'installed:'; ls -l "$ROOT/usr/local/bin/bixi-wifi-rebind.sh" "$ROOT/etc/systemd/system/bixi-wifi-rebind.service" "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-wifi-rebind.service" "$ROOT/etc/systemd/system/sleep.target"
sync
umount "$ROOT"
echo "WIFI_REBIND_AND_SUSPEND_MASK_OK"
