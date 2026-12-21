#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/hexunits
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-hexagonrpcd-units-1/bixi-hex-units.tar.gz
TAR_SHA=332121f0eb8d95d5bc58d339e94dfb45477c649e36681ef1188d26f33ce22a3d

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$URL" -o "$W/hex-units.tar.gz"
echo "$TAR_SHA  $W/hex-units.tar.gz" | sha256sum -c -
tar -C "$ROOT" -xzf "$W/hex-units.tar.gz"
chmod 755 "$ROOT/usr/lib/systemd/system-generators/phonewave-tail"

# Remove old non-template hexagonrpcd unit enablement links (they never started with bixi's tail).
find "$ROOT/etc/systemd/system" "$ROOT/usr/lib/systemd/system" -path '*/wants/*' \( -name 'hexagonrpcd.service' -o -name 'hexagonrpcd-stock-sensors.service' \) -delete 2>/dev/null || true

# Mask the old non-template units so nothing can start them by mistake.
ln -sf /dev/null "$ROOT/etc/systemd/system/hexagonrpcd.service"
ln -sf /dev/null "$ROOT/etc/systemd/system/hexagonrpcd-stock-sensors.service"

# Enable the template instance for the ADSP directly, in addition to phonewave-tail's rule.
mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
ln -sf /usr/lib/systemd/system/hexagonrpcd@.service "$ROOT/etc/systemd/system/multi-user.target.wants/hexagonrpcd@adsp.service"

sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_HEXAGONRPCD_UNITS_OK"
