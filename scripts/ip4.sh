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
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-probe-v4
SHA=c2df1e781f0300c2456bc9feabb2f15914bb46b05447a6ab46a42c5ac5f7d6ed
curl -fSL "$URL" -o "$ROOT/usr/local/bin/p4.tmp"
echo "$SHA  $ROOT/usr/local/bin/p4.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/p4.tmp" "$ROOT/usr/local/bin/p4"
chmod 755 "$ROOT/usr/local/bin/p4"
echo "INSTALLED_p4"
