#!/system/bin/sh
# Install missing phonewave bixi rootfs configs (logind override, haptics udev rule,
# wireplumber card config) and remove the temporary bixi-wifi-debug diagnostic service.
# Leaves /etc/udev/rules.d/70-bixi-touchscreen.rules intact.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

# 1. Override 70-phone-lid.conf so logind does not lock/suspend on clamshell lid or power key.
mkdir -p "$ROOT/etc/systemd/logind.conf.d"
cat > "$ROOT/etc/systemd/logind.conf.d/bixi.conf" <<'EOF'
[Login]
# Denial owns the power key: it wakes and blanks the display.
HandlePowerKey=ignore
HandlePowerKeyLongPress=ignore
# Override phonewave-system's 70-phone-lid.conf ('b' > '7'): never lock or suspend
# from systemd-logind on lid state changes on the clamshell foldable.
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
HandleLidSwitchDocked=ignore
EOF
chown root:root "$ROOT/etc/systemd/logind.conf.d/bixi.conf"
chmod 644 "$ROOT/etc/systemd/logind.conf.d/bixi.conf"

# 2. Haptics udev rule for PMIH0108.
mkdir -p "$ROOT/etc/udev/rules.d"
cat > "$ROOT/etc/udev/rules.d/70-hapticd-qcom-spmi-haptics.rules" <<'EOF'
# Let hapticd drive the haptics of the Qualcomm PMIC (PMIH0108 on the Xiaomi MIX Flip 2).
ACTION!="remove", SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="qcom-spmi-haptics", ENV{HAPTICD_DEVICE}="1", ENV{HAPTICD_ID}="builtin"
EOF
chown root:root "$ROOT/etc/udev/rules.d/70-hapticd-qcom-spmi-haptics.rules"
chmod 644 "$ROOT/etc/udev/rules.d/70-hapticd-qcom-spmi-haptics.rules"

# 3. WirePlumber soft-mixer & card description (only if absent).
if [ ! -e "$ROOT/etc/wireplumber/wireplumber.conf.d/51-bixi-audio.conf" ]; then
  mkdir -p "$ROOT/etc/wireplumber/wireplumber.conf.d"
  cat > "$ROOT/etc/wireplumber/wireplumber.conf.d/51-bixi-audio.conf" <<'EOF'
# Software mixer & human-readable card description for Xiaomi MIX Flip 2 (bixi).
monitor.alsa.rules = [
  {
    matches = [
      { device.name = "alsa_card.platform-sound" }
      { device.name = "alsa_card.Xiaomi-MIX-Flip-2" }
    ]
    actions = {
      update-props = {
        api.alsa.soft-mixer = true
        device.description = "Xiaomi MIX Flip 2"
      }
    }
  }
]
EOF
  chown root:root "$ROOT/etc/wireplumber/wireplumber.conf.d/51-bixi-audio.conf"
  chmod 644 "$ROOT/etc/wireplumber/wireplumber.conf.d/51-bixi-audio.conf"
  echo "INSTALLED 51-bixi-audio.conf"
fi

# 4. Remove temporary WiFi GPIO/pwrseq diagnostic service now that WiFi is fixed.
rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-wifi-debug.service"
rm -f "$ROOT/etc/systemd/system/bixi-wifi-debug.service"
rm -f "$ROOT/usr/local/bin/bixi-wifi-debug.sh"

ls -l "$ROOT/etc/systemd/logind.conf.d/bixi.conf" "$ROOT/etc/udev/rules.d/70-bixi-touchscreen.rules" "$ROOT/etc/udev/rules.d/70-hapticd-qcom-spmi-haptics.rules"
sync
umount "$ROOT"
echo "BIXI_OVERLAYS_OK"
