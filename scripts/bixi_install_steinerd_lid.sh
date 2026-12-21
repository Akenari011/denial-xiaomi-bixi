#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/steinerd-lid
BIN_SHA=a944dc8fdfbcbe724721de9faba13f9a08367e5d583bc62afbab830544dea5c7
SVC_SHA=af233addc7ea44790916e7523e380766b9c1b4a43ff0b7d9c5a9f6bbb771a6df
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-lid-78d3509

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/bin/steinerd" ] || { echo "NO_STEINERD"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$BASE/steinerd" -o "$W/steinerd"
curl -fL "$BASE/steinerd.service" -o "$W/steinerd.service"
echo "$BIN_SHA  $W/steinerd" | sha256sum -c -
echo "$SVC_SHA  $W/steinerd.service" | sha256sum -c -

if [ ! -f "$ROOT/usr/bin/steinerd.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/bin/steinerd" "$ROOT/usr/bin/steinerd.bak-pre-lid"
fi
if [ ! -f "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/lib/systemd/system/steinerd.service" "$ROOT/usr/lib/systemd/system/steinerd.service.bak-pre-lid"
fi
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

echo "$BIN_SHA  $ROOT/usr/bin/steinerd" | sha256sum -c -
echo "$SVC_SHA  $ROOT/usr/lib/systemd/system/steinerd.service" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_STEINERD_LID_OK"
