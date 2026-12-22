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
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-probe-v5
SHA=b03b90172fda67b907137b24f526591a5d20da2c9505e2a9e9898c7ce600df45
curl -fSL "$URL" -o "$ROOT/usr/local/bin/p5.tmp"
echo "$SHA  $ROOT/usr/local/bin/p5.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/p5.tmp" "$ROOT/usr/local/bin/p5"
chmod 755 "$ROOT/usr/local/bin/p5"
echo "INSTALLED_p5"
