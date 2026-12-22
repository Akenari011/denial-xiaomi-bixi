#!/system/bin/sh
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: slot=$SLOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT"
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-probe-v2
SHA=5d952108a64e2001fdb3375937cecace407330219d0cebb0b4090fffa3f712de
curl -fSL "$URL" -o "$ROOT/usr/local/bin/p2.tmp"
echo "$SHA  $ROOT/usr/local/bin/p2.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/p2.tmp" "$ROOT/usr/local/bin/p2"
chmod 755 "$ROOT/usr/local/bin/p2"
echo "INSTALLED_p2"
