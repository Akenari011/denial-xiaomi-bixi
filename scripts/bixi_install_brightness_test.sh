#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/usr/local/bin" "$ROOT/etc/systemd/system/multi-user.target.wants"
cat > "$ROOT/usr/local/bin/bixi-brightness-test.sh" <<'EOF'
#!/bin/sh
sleep 8
echo "bixi-brightness-test: start"
for d in /sys/class/backlight/*; do
  [ -d "$d" ] || continue
  [ -r "$d/max_brightness" ] || continue
  max=$(cat "$d/max_brightness" 2>/dev/null || true)
  before=$(cat "$d/brightness" 2>/dev/null || true)
  echo "bixi-brightness-test: $(basename "$d") before=$before max=$max"
  if [ -n "$max" ] && [ -w "$d/brightness" ]; then
    echo "$max" > "$d/brightness" 2>/dev/null || true
  fi
  after=$(cat "$d/brightness" 2>/dev/null || true)
  echo "bixi-brightness-test: $(basename "$d") after=$after"
done
sync
EOF
chmod 755 "$ROOT/usr/local/bin/bixi-brightness-test.sh"
cat > "$ROOT/etc/systemd/system/bixi-brightness-test.service" <<'EOF'
[Unit]
Description=Set bixi backlights to maximum for outer-panel diagnosis
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sh /usr/local/bin/bixi-brightness-test.sh
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
ln -sf /etc/systemd/system/bixi-brightness-test.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-brightness-test.service"
sync
umount "$ROOT"
echo "INSTALL_BRIGHTNESS_TEST_OK"
