#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/hexagonrpcd-odm
BIN_SHA=c9f63de2465f73654239869032b1e06a1e9a5a1a4cce9ca068597680d2b7c744
LIB_SHA=f78cd213202412564c4051c16db5c2e3737d63f7d57c7e7ce3df0f976de99867
SCRIPT_SHA=84746fab959ef81913523241eecece153fd06b82c54ea443303c5a4f62338cea
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-hexagonrpcd-22a46f4

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/bin/hexagonrpcd" ] || { echo "NO_HEXAGONRPCD"; exit 1; }
[ -f "$ROOT/usr/lib/libhexagonrpc.so.0.5" ] || { echo "NO_LIBHEXAGONRPC"; exit 1; }
[ -f "$ROOT/usr/lib/hexagonrpcd/stock-sensors" ] || { echo "NO_STOCK_SENSORS"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "$BASE/hexagonrpcd" -o "$W/hexagonrpcd"
curl -fL "$BASE/libhexagonrpc.so.0.5" -o "$W/libhexagonrpc.so.0.5"
curl -fL "$BASE/stock-sensors" -o "$W/stock-sensors"
echo "$BIN_SHA  $W/hexagonrpcd" | sha256sum -c -
echo "$LIB_SHA  $W/libhexagonrpc.so.0.5" | sha256sum -c -
echo "$SCRIPT_SHA  $W/stock-sensors" | sha256sum -c -

for F in /usr/bin/hexagonrpcd /usr/lib/libhexagonrpc.so.0.5 /usr/lib/hexagonrpcd/stock-sensors; do
  if [ ! -f "$ROOT$F.bak-pre-odm" ]; then cp -a "$ROOT$F" "$ROOT$F.bak-pre-odm"; fi
done
cp "$W/hexagonrpcd" "$ROOT/usr/bin/hexagonrpcd.new" && chmod 755 "$ROOT/usr/bin/hexagonrpcd.new" && mv "$ROOT/usr/bin/hexagonrpcd.new" "$ROOT/usr/bin/hexagonrpcd"
cp "$W/libhexagonrpc.so.0.5" "$ROOT/usr/lib/libhexagonrpc.so.0.5.new" && chmod 755 "$ROOT/usr/lib/libhexagonrpc.so.0.5.new" && mv "$ROOT/usr/lib/libhexagonrpc.so.0.5.new" "$ROOT/usr/lib/libhexagonrpc.so.0.5"
cp "$W/stock-sensors" "$ROOT/usr/lib/hexagonrpcd/stock-sensors.new" && chmod 755 "$ROOT/usr/lib/hexagonrpcd/stock-sensors.new" && mv "$ROOT/usr/lib/hexagonrpcd/stock-sensors.new" "$ROOT/usr/lib/hexagonrpcd/stock-sensors"

echo "$BIN_SHA  $ROOT/usr/bin/hexagonrpcd" | sha256sum -c -
echo "$LIB_SHA  $ROOT/usr/lib/libhexagonrpc.so.0.5" | sha256sum -c -
echo "$SCRIPT_SHA  $ROOT/usr/lib/hexagonrpcd/stock-sensors" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_HEXAGONRPCD_ODM_OK"
