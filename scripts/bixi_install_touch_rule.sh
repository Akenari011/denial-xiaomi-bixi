#!/system/bin/sh
# Install phonewave's 70-bixi-touchscreen.rules into /etc/udev/rules.d/ so deniald binds
# synaptics_tcm_touch -> DSI-1 (inner) and Goodix Berlin Capacitive TouchScreen -> DSI-2 (outer).
# Also reports current rootfs overlay rules and modem/fingerprint readiness (read-only).
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

echo "=== BEFORE ==="
ls -l "$ROOT/usr/lib/udev/rules.d/70-bixi-touchscreen.rules" "$ROOT/etc/udev/rules.d/70-bixi-touchscreen.rules" 2>&1 || true
cat "$ROOT/usr/lib/udev/rules.d/70-bixi-touchscreen.rules" 2>/dev/null || true

mkdir -p "$ROOT/etc/udev/rules.d"
cat > "$ROOT/etc/udev/rules.d/70-bixi-touchscreen.rules" <<'EOF'
# Bind Xiaomi MIX Flip 2 (bixi) touchscreens to their Wayland outputs (Denial / wlroots).
# Inner display (DSI-1, 1224x2912): mainline synaptics_tcm_spi.c registers "synaptics_tcm_touch".
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="synaptics_tcm_touch", ENV{WL_OUTPUT}="DSI-1"
# Cover display (DSI-2, 1208x1392): mainline goodix_berlin_core.c registers "Goodix Berlin Capacitive TouchScreen"
# (stock Android reports "goodix_ts"; legacy goodix.c registers "Goodix Capacitive TouchScreen").
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="Goodix Berlin Capacitive TouchScreen", ENV{WL_OUTPUT}="DSI-2"
EOF
chown root:root "$ROOT/etc/udev/rules.d/70-bixi-touchscreen.rules"
chmod 644 "$ROOT/etc/udev/rules.d/70-bixi-touchscreen.rules"

echo "=== AFTER ==="
ls -l "$ROOT/etc/udev/rules.d/70-bixi-touchscreen.rules"

echo "=== Read-only snapshot of other bixi rootfs configs ==="
ls -l "$ROOT/etc/systemd/logind.conf.d/bixi.conf" "$ROOT/usr/lib/systemd/logind.conf.d/bixi.conf" 2>&1 || true
ls -l "$ROOT/usr/lib/dmail/modem-setup" "$ROOT/etc/dmail/device.toml" 2>&1 || true
ls -l "$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker" "$ROOT/usr/lib/systemd/system/gf3626-qtee-resident.service" 2>&1 || true
grep -q ipa_expected "$ROOT/usr/lib/dmail/modem-setup" 2>/dev/null && echo "modem-setup=new" || echo "modem-setup=old-or-missing"
ls -l "$ROOT/etc/systemd/system/sleep.target" "$ROOT/etc/systemd/system/suspend.target" 2>&1 || true
ls -l "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-wifi-debug.service" 2>&1 || true
sync
umount "$ROOT"
echo "TOUCH_RULE_INSTALLED_OK"
