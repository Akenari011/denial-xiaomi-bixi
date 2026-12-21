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

mkdir -p "$ROOT/usr/local/bin"
cat > "$ROOT/usr/local/bin/bixi-sensor-probe.sh" <<'EOF'
#!/bin/sh
OUT=/var/log/bixi-sensor-probe.txt
{
  echo '=== date ==='; date
  echo '=== cmdline ==='; cat /proc/cmdline 2>&1
  echo '=== mounts odm/vendor/super ==='; grep -E ' /(odm|vendor|super) ' /proc/mounts 2>&1
  echo '=== /run/hexagonrpcd ==='; ls -laR /run/hexagonrpcd 2>&1
  echo '=== odm sensors config ==='; ls -la /run/hexagonrpcd/odm/sensors/config 2>&1
  echo '=== sensor config hinge/flip ==='; ls -la /run/hexagonrpcd/sensors/config 2>&1 | grep -iE 'hinge|flip|hall|ak991|lsm6'
  echo '=== registry hinge/flip ==='; ls -la /run/hexagonrpcd/sensors/registry 2>&1 | grep -iE 'hinge|flip|hall'
  echo '=== steinerctl list ==='; /usr/bin/steinerctl list 2>&1
  echo '=== steinerctl hinge/flip ==='; /usr/bin/steinerctl list hinge_angle flip_status oem_hinge_angle sns_oem_hinge_angle 2>&1
  echo '=== processes ==='; ps w 2>&1 | grep -E 'hexagon|steiner|stock-sensors|adsprpc'
} > "$OUT" 2>&1
EOF
chmod 755 "$ROOT/usr/local/bin/bixi-sensor-probe.sh"

cat > "$ROOT/etc/systemd/system/bixi-sensor-probe.service" <<'EOF'
[Unit]
Description=Probe bixi ADSP sensor configuration and hinge sensor
After=hexagonrpcd@adsp.service steinerd.service
Requires=hexagonrpcd@adsp.service
Wants=steinerd.service

[Service]
Type=oneshot
ExecStartPre=/bin/sleep 5
ExecStart=/bin/sh /usr/local/bin/bixi-sensor-probe.sh

[Install]
WantedBy=multi-user.target
EOF
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
ln -sf ../bixi-sensor-probe.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-sensor-probe.service"
sync
umount "$ROOT"
echo "INSTALL_SENSOR_PROBE_OK"
