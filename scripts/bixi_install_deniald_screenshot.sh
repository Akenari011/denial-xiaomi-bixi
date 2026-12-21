#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/deniald-shot
BIN_SHA=0c278be139b2154eb5d9766bae79426d198694e834cb3961d377b363e1620bdb
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-deniald-shot-7f626b0/deniald

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/bin/deniald" ] || { echo "NO_DENIALD"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$URL" -o "$W/deniald"
echo "$BIN_SHA  $W/deniald" | sha256sum -c -
if [ ! -f "$ROOT/usr/bin/deniald.bak-pre-shot" ]; then cp -a "$ROOT/usr/bin/deniald" "$ROOT/usr/bin/deniald.bak-pre-shot"; fi
cp "$W/deniald" "$ROOT/usr/bin/deniald.new" && chmod 755 "$ROOT/usr/bin/deniald.new" && mv "$ROOT/usr/bin/deniald.new" "$ROOT/usr/bin/deniald"
echo "$BIN_SHA  $ROOT/usr/bin/deniald" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_DENIALD_SHOT_OK"
