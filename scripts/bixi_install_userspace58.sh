#!/system/bin/sh
# Install updated deniald (cover DSI-2 side-lying rotation fix) and
# dmail (460-x PLMN decoding + NR5G signal TLV 0x17) from bixi-userspace-58.
# Backs up previous binaries once before replacing, verifies SHA256.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi-us58
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-userspace-58
DENIALD_SHA=b419f377e83f90e697be41b7d38a197eed7df0f6351de99b912c70b1dd191683
DMAIL_SHA=21c7a3ad1570b510f065b0403307bf17f616e824c203e09914d2b8a3c20cfa5b

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W"

curl -fL "$BASE/deniald" -o "$W/deniald"
curl -fL "$BASE/dmail" -o "$W/dmail"
echo "$DENIALD_SHA  $W/deniald" | sha256sum -c -
echo "$DMAIL_SHA  $W/dmail" | sha256sum -c -

if [ -f "$ROOT/usr/bin/deniald" ] && [ ! -f "$ROOT/usr/bin/deniald.bak-pre58" ]; then
  cp -a "$ROOT/usr/bin/deniald" "$ROOT/usr/bin/deniald.bak-pre58"
fi
if [ -f "$ROOT/usr/bin/dmail" ] && [ ! -f "$ROOT/usr/bin/dmail.bak-pre58" ]; then
  cp -a "$ROOT/usr/bin/dmail" "$ROOT/usr/bin/dmail.bak-pre58"
fi

cp -f "$W/deniald" "$ROOT/usr/bin/deniald.new" && chmod 755 "$ROOT/usr/bin/deniald.new" && mv "$ROOT/usr/bin/deniald.new" "$ROOT/usr/bin/deniald"
cp -f "$W/dmail" "$ROOT/usr/bin/dmail.new" && chmod 755 "$ROOT/usr/bin/dmail.new" && mv "$ROOT/usr/bin/dmail.new" "$ROOT/usr/bin/dmail"
echo "$DENIALD_SHA  $ROOT/usr/bin/deniald" | sha256sum -c -
echo "$DMAIL_SHA  $ROOT/usr/bin/dmail" | sha256sum -c -

sync
umount "$ROOT"
rm -rf "$W"
echo "USERSPACE_58_OK"
