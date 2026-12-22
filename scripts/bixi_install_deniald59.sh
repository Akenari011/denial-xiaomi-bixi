#!/system/bin/sh
# Install deniald (bixi-cover-rot @ 4d7a212, CI 50971435827) with full
# DSI-2 cover auto-rotation fix (Normal<->Rotate180 + Rotate90<->Rotate270).
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi-d59
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-userspace-59/deniald
SHA=4fcbb1f226f4ba16b24b851bc380b58cefc0f8ec4975c1e9e6169a5f4c65a755

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W"
curl -fL "$URL" -o "$W/deniald"
echo "$SHA  $W/deniald" | sha256sum -c -
cp -f "$W/deniald" "$ROOT/usr/bin/deniald.new" && chmod 755 "$ROOT/usr/bin/deniald.new" && mv "$ROOT/usr/bin/deniald.new" "$ROOT/usr/bin/deniald"
echo "$SHA  $ROOT/usr/bin/deniald" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "DENIALD_59_OK"
