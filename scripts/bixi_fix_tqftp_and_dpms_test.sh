#!/system/bin/sh
# 1. Read-only inspect persist/rfs/msm/mpss and copy into /var/lib/tqftpserv if missing
#    (fixes empty .from-persist -> Smart Transmit License Check Failure (1,1,1)).
# 2. Add reversible udev rule keeping ae00000.display-subsystem power/control=on
#    to test if mdss_runtime_suspend freezes the system on last-panel DPMS off.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
PER=/data/local/tmp/per
cleanup() {
  umount /data/local/tmp/per 2>/dev/null || true
  umount "$ROOT" 2>/dev/null || true
}
trap cleanup EXIT
cleanup

mkdir -p "$ROOT" "$PER"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }
if [ -d /mnt/vendor/persist/rfs ]; then
  PER=/mnt/vendor/persist
  echo "USING_LIVE_PERSIST=/mnt/vendor/persist"
elif [ -d /persist/rfs ]; then
  PER=/persist
  echo "USING_LIVE_PERSIST=/persist"
else
  mount -t ext4 -o ro,noload /dev/block/by-name/persist "$PER" || { echo "MOUNT_PERSIST_FAILED"; exit 1; }
fi

echo "=== persist rfs layout ==="
ls -la "$PER/rfs/msm/mpss" 2>&1 || true
find "$PER/rfs/msm/mpss" -maxdepth 4 2>/dev/null | head -n 40 || true

if [ -d "$PER/rfs/msm/mpss" ]; then
  mkdir -p -m 0700 "$ROOT/var/lib/tqftpserv"
  cp -Rn "$PER/rfs/msm/mpss/." "$ROOT/var/lib/tqftpserv/"
  touch "$ROOT/var/lib/tqftpserv/.from-persist"
  echo "COPIED_PERSIST_MPSS_TO_TQFTPSERV"
  find "$ROOT/var/lib/tqftpserv" -maxdepth 4 2>/dev/null | head -n 40 || true
else
  echo "NO_PERSIST_RFS_MPSS_DIR"
  ls -la "$PER/rfs" 2>&1 || true
fi

# Keep MDSS power/control=on to test if mdss_runtime_suspend causes DPMS-off freeze.
# Undo: rm /etc/udev/rules.d/99-bixi-mdss-pm.rules
mkdir -p "$ROOT/etc/udev/rules.d"
cat > "$ROOT/etc/udev/rules.d/99-bixi-mdss-pm.rules" <<'EOF'
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae00000.display-subsystem", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae01000.display-controller", ATTR{power/control}="on"
EOF
echo "WROTE_MDSS_PM_RULE"

sync
cleanup
echo "TQFTP_AND_MDSS_PM_OK"
