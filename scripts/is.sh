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
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-ssgtzd
SHA=7b8814c8d3cd73827f108976e43faa0c89dd9f8f2f599cce80e6992e2e2f5667
curl -fSL "$URL" -o "$ROOT/usr/local/bin/ssg.tmp"
echo "$SHA  $ROOT/usr/local/bin/ssg.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/ssg.tmp" "$ROOT/usr/local/bin/ssg"
chmod 755 "$ROOT/usr/local/bin/ssg"
echo "INSTALLED_ssg"
