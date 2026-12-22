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
URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-pfm-probe-v3
SHA=a100672a86f3aa2aec9676091153b7c004b8b00241ca50ab60556941b45acb41
curl -fSL "$URL" -o "$ROOT/usr/local/bin/p3.tmp"
echo "$SHA  $ROOT/usr/local/bin/p3.tmp" | sha256sum -c -
mv "$ROOT/usr/local/bin/p3.tmp" "$ROOT/usr/local/bin/p3"
chmod 755 "$ROOT/usr/local/bin/p3"
echo "INSTALLED_p3"
