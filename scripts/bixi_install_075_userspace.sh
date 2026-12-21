#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi075fix
DENIALD_SHA=4b12bfa6aeaa020d8982519f612550cd5b4718dbff8d4aa46cd2b577d11732f2
STEINERD_SHA=a944dc8fdfbcbe724721de9faba13f9a08367e5d583bc62afbab830544dea5c7
SERVICE_SHA=af233addc7ea44790916e7523e380766b9c1b4a43ff0b7d9c5a9f6bbb771a6df
DENIALD_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-deniald-075-e27556a/deniald
STEINERD_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-lid-78d3509/steinerd
SERVICE_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-svc-7b2ed87/steinerd.service

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/bin/deniald" ] || { echo "NO_DENIALD"; exit 1; }
[ -f "$ROOT/usr/bin/steinerd" ] || { echo "NO_STEINERD"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$DENIALD_URL" -o "$W/deniald"
curl -fL "$STEINERD_URL" -o "$W/steinerd"
curl -fL "$SERVICE_URL" -o "$W/steinerd.service"
echo "$DENIALD_SHA  $W/deniald" | sha256sum -c -
echo "$STEINERD_SHA  $W/steinerd" | sha256sum -c -
echo "$SERVICE_SHA  $W/steinerd.service" | sha256sum -c -

if [ ! -f "$ROOT/usr/bin/deniald.bak-pre-075" ]; then
  cp -a "$ROOT/usr/bin/deniald" "$ROOT/usr/bin/deniald.bak-pre-075"
fi
if [ ! -f "$ROOT/usr/bin/steinerd.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/bin/steinerd" "$ROOT/usr/bin/steinerd.bak-pre-lid"
fi
if [ ! -f "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/lib/systemd/system/steinerd.service" "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid"
fi

cp "$W/deniald" "$ROOT/usr/bin/deniald.new"
chmod 755 "$ROOT/usr/bin/deniald.new"
mv "$ROOT/usr/bin/deniald.new" "$ROOT/usr/bin/deniald"
cp "$W/steinerd" "$ROOT/usr/bin/steinerd.new"
chmod 755 "$ROOT/usr/bin/steinerd.new"
mv "$ROOT/usr/bin/steinerd.new" "$ROOT/usr/bin/steinerd"
cp "$W/steinerd.service" "$ROOT/usr/lib/systemd/system/steinerd.service.new"
chmod 644 "$ROOT/usr/lib/systemd/system/steinerd.service.new"
mv "$ROOT/usr/lib/systemd/system/steinerd.service.new" "$ROOT/usr/lib/systemd/system/steinerd.service"

mkdir -p "$ROOT/etc/modules-load.d"
if ! grep -qx uinput "$ROOT/etc/modules-load.d/uinput.conf" 2>/dev/null; then
  echo uinput > "$ROOT/etc/modules-load.d/uinput.conf"
fi

echo "$DENIALD_SHA  $ROOT/usr/bin/deniald" | sha256sum -c -
echo "$STEINERD_SHA  $ROOT/usr/bin/steinerd" | sha256sum -c -
echo "$SERVICE_SHA  $ROOT/usr/lib/systemd/system/steinerd.service" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_USERSPACE_FIXES_OK"
