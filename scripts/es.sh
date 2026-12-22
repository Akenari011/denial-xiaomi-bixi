#!/system/bin/sh
# Enable bixi-ssgtzd.service on Denial rootfs from Slot B root.
# Waits up to 60s for modem SSGSCA(85) on QRTR, then runs /usr/local/bin/ssg --daemon.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: slot=$SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT"
[ -x "$ROOT/usr/local/bin/ssg" ] || { echo "MISSING /usr/local/bin/ssg"; exit 1; }
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
cat > "$ROOT/etc/systemd/system/bixi-ssgtzd.service" <<'EOF'
[Unit]
Description=Minimal QRTR SSGSCA(85) <-> QTEE tzsc bridge for bixi Smart Transmit
After=local-fs.target dmail.service
ConditionPathExists=/dev/tee0

[Service]
Type=simple
ExecStartPre=/bin/sh -c 'i=0; while [ $i -lt 30 ]; do qrtr-lookup 2>/dev/null | grep -q "^ *85 " && exit 0; i=$((i+1)); sleep 2; done; exit 0'
ExecStart=/usr/local/bin/ssg --daemon
Restart=no

[Install]
WantedBy=multi-user.target
EOF
ln -sf ../bixi-ssgtzd.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-ssgtzd.service"
echo "ENABLED_bixi-ssgtzd.service"
