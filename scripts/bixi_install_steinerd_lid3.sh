#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/steinerd-lid3
BIN_SHA=8ff0b64286cf4287587d088ffb24ef87d46b99f870a9026cd03f1b5bc3493670
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-lid-9464341/steinerd

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/bin/steinerd" ] || { echo "NO_STEINERD"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$URL" -o "$W/steinerd"
echo "$BIN_SHA  $W/steinerd" | sha256sum -c -
if [ ! -f "$ROOT/usr/bin/steinerd.bak-pre-lid3" ]; then cp -a "$ROOT/usr/bin/steinerd" "$ROOT/usr/bin/steinerd.bak-pre-lid3"; fi
cp "$W/steinerd" "$ROOT/usr/bin/steinerd.new" && chmod 755 "$ROOT/usr/bin/steinerd.new" && mv "$ROOT/usr/bin/steinerd.new" "$ROOT/usr/bin/steinerd"
echo "$BIN_SHA  $ROOT/usr/bin/steinerd" | sha256sum -c -

# Remove the failed boot probe service installed earlier.
rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-sensor-probe.service"
rm -f "$ROOT/etc/systemd/system/bixi-sensor-probe.service"
rm -f "$ROOT/usr/local/bin/bixi-sensor-probe.sh"
rm -f "$ROOT/var/log/bixi-sensor-probe.txt"

sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_STEINERD_LID3_OK"
