#!/system/bin/sh
# Install bixi-pfm-probe into /usr/local/bin/p on Denial rootfs from Slot B root.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT"
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-probe
SHA=2c360069bbee444c56d1953a9a775d35c032d36076cf67d0406bec5829d13aca
curl -fSL "$URL" -o "$ROOT/usr/local/bin/p.tmp"
echo "$SHA  $ROOT/usr/local/bin/p.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/p.tmp" "$ROOT/usr/local/bin/p"
chmod 755 "$ROOT/usr/local/bin/p"
echo "PROBE_INSTALLED_AS_p"
