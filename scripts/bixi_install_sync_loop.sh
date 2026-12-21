#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
cat > "$ROOT/usr/local/bin/bixi-sync-loop.sh" <<'EOF'
#!/bin/sh
while true; do
  sync
  sleep 1
done
EOF
chmod 755 "$ROOT/usr/local/bin/bixi-sync-loop.sh"
cat > "$ROOT/etc/systemd/system/bixi-sync-loop.service" <<'EOF'
[Unit]
Description=Sync bixi rootfs every second (screenshot diagnosis)
After=local-fs.target

[Service]
Type=simple
ExecStart=/bin/sh /usr/local/bin/bixi-sync-loop.sh
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
ln -sf /etc/systemd/system/bixi-sync-loop.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-sync-loop.service"
sync
umount "$ROOT"
echo "INSTALL_SYNC_LOOP_OK"
