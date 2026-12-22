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
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-probe-v6
SHA=c90616cfda0ac7e132385314a71cbaba12d1d6be86ca32d970cc52800d062295
curl -fSL "$URL" -o "$ROOT/usr/local/bin/p6.tmp"
echo "$SHA  $ROOT/usr/local/bin/p6.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/p6.tmp" "$ROOT/usr/local/bin/p6"
chmod 755 "$ROOT/usr/local/bin/p6"
echo "INSTALLED_p6"
