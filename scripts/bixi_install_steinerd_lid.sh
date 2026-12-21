#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/steinerd-lid
SHA=238fa058564214b9a70a08cc00607c51baa4149646c87fc585ae985731c546ad
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-lid-3d4057e/steinerd

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/bin/steinerd" ] || { echo "NO_STEINERD"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$URL" -o "$W/steinerd"
echo "$SHA  $W/steinerd" | sha256sum -c -

if [ ! -f "$ROOT/usr/bin/steinerd.bak-pre-lid" ]; then
  cp -a "$ROOT/usr/bin/steinerd" "$ROOT/usr/bin/steinerd.bak-pre-lid"
fi
cp "$W/steinerd" "$ROOT/usr/bin/steinerd.new"
chmod 755 "$ROOT/usr/bin/steinerd.new"
mv "$ROOT/usr/bin/steinerd.new" "$ROOT/usr/bin/steinerd"

mkdir -p "$ROOT/etc/modules-load.d"
if ! grep -qx uinput "$ROOT/etc/modules-load.d/uinput.conf" 2>/dev/null; then
  echo uinput > "$ROOT/etc/modules-load.d/uinput.conf"
fi
if ls "$ROOT"/usr/lib/modules/*/kernel/drivers/input/misc/uinput.ko* >/dev/null 2>&1; then
  echo UINPUT_MODULE_OK
else
  echo "WARN: uinput module missing in rootfs"
fi

echo "$SHA  $ROOT/usr/bin/steinerd" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_STEINERD_LID_OK"
