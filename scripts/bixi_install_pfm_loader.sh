#!/system/bin/sh
# Install bixi-pfm-loader + systemd unit on Denial rootfs from Slot B root:
#   - Copies the 7 .pfm.inst licenses read-only from /mnt/vendor/persist/data/pfm/licenses/
#     into /var/lib/bixi-pfm/licenses/ (chmod 0600). Never modifies persist.
#   - Installs static aarch64 /usr/local/bin/bixi-pfm-loader (SHA256 verified).
#   - Enables bixi-pfm-loader.service (Before=dmail.service) so Smart Transmit (1118)
#     and the other 6 SM8750 platform licenses are loaded into QTEE 5.2.0 via /dev/tee0.
# Never touches Slot B or boot_a.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
PER=/mnt/vendor/persist/data/pfm/licenses
BIN_SHA=beaa4ba009ee1616a13845f166b3a32db836b60c2e3e3ac57ce88b01d669d13e
BIN_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-loader

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }

[ -d "$PER" ] || { echo "MISSING $PER"; exit 1; }
LIC_DST="$ROOT/var/lib/bixi-pfm/licenses"
mkdir -p "$LIC_DST" "$ROOT/usr/local/bin" "$ROOT/etc/systemd/system/multi-user.target.wants"
chmod 700 "$ROOT/var/lib/bixi-pfm" "$LIC_DST"

COUNT=0
for f in "$PER"/*.pfm.inst; do
  [ -f "$f" ] || continue
  cp -f "$f" "$LIC_DST/"
  COUNT=$((COUNT + 1))
done
chmod 600 "$LIC_DST"/*.pfm.inst
echo "COPIED_LICENSES=$COUNT"
[ "$COUNT" -gt 0 ] || { echo "NO_LICENSES_COPIED"; exit 1; }

curl -fL "$BIN_URL" -o "$ROOT/usr/local/bin/bixi-pfm-loader.tmp"
echo "$BIN_SHA  $ROOT/usr/local/bin/bixi-pfm-loader.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/bixi-pfm-loader.tmp" "$ROOT/usr/local/bin/bixi-pfm-loader"
chmod 755 "$ROOT/usr/local/bin/bixi-pfm-loader"

cat > "$ROOT/etc/systemd/system/bixi-pfm-loader.service" <<'EOF'
[Unit]
Description=Load Qualcomm SM8750 PFM licenses (Smart Transmit) into QTEE
After=local-fs.target systemd-udev-settle.service
Before=dmail.service
ConditionPathExists=/dev/tee0

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/bin/bixi-pfm-loader /var/lib/bixi-pfm/licenses
SuccessExitStatus=0 5

[Install]
WantedBy=multi-user.target
EOF

ln -sf ../bixi-pfm-loader.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-pfm-loader.service"
echo "PFM_LOADER_INSTALLED_OK"
