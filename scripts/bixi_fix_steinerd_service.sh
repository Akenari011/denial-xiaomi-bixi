#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/steinerd-svc
SVC_SHA=af233addc7ea44790916e7523e380766b9c1b4a43ff0b7d9c5a9f6bbb771a6df
SVC_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-svc-7b2ed87/steinerd.service

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/lib/systemd/system/steinerd.service" ] || { echo "NO_SERVICE"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$SVC_URL" -o "$W/steinerd.service"
echo "$SVC_SHA  $W/steinerd.service" | sha256sum -c -
cp "$W/steinerd.service" "$ROOT/usr/lib/systemd/system/steinerd.service.new"
chmod 644 "$ROOT/usr/lib/systemd/system/steinerd.service.new"
mv "$ROOT/usr/lib/systemd/system/steinerd.service.new" "$ROOT/usr/lib/systemd/system/steinerd.service"
echo "$SVC_SHA  $ROOT/usr/lib/systemd/system/steinerd.service" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "FIX_STEINERD_SERVICE_OK"
