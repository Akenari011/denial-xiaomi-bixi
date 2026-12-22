#!/system/bin/sh
# Expand /etc/udev/rules.d/99-bixi-mdss-pm.rules to keep MDSS, DPU, both DSI
# hosts and both DSI PHYs at power/control=on (reversible).
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

mkdir -p "$ROOT/etc/udev/rules.d"
cat > "$ROOT/etc/udev/rules.d/99-bixi-mdss-pm.rules" <<'EOF'
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae00000.display-subsystem", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae01000.display-controller", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae94000.dsi", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae95000.phy", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae96000.dsi", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="ae97000.phy", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="3f40000.ipa", ATTR{power/control}="on"
EOF
cat "$ROOT/etc/udev/rules.d/99-bixi-mdss-pm.rules"
sync
umount "$ROOT"
echo "MDSS_PM_RULE_UPDATED"
