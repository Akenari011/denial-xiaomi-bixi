#!/system/bin/sh
# Install dmail (bixi-dmail-fix @ 0384237, CI 50977966167):
#   - VOICE_PS_PREFERRED (stops 5G SA/NSA from immediately dropping to 4G)
#   - 460-x PLMN decoding (fixes garbled carrier name)
#   - NR5G signal TLV 0x17 parsing
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi-dm60
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-userspace-60/dmail
SHA=7958c2072687cd9404564af50d28845ba28f0541de7c1d75476a51cca10f75b7

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W"
curl -fL "$URL" -o "$W/dmail"
echo "$SHA  $W/dmail" | sha256sum -c -
cp -f "$W/dmail" "$ROOT/usr/bin/dmail.new" && chmod 755 "$ROOT/usr/bin/dmail.new" && mv "$ROOT/usr/bin/dmail.new" "$ROOT/usr/bin/dmail"
echo "$SHA  $ROOT/usr/bin/dmail" | sha256sum -c -
sync
umount "$ROOT"
rm -rf "$W"
echo "DMAIL_60_OK"
