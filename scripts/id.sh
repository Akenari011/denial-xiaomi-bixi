#!/system/bin/sh
# Install updated dmail (fce621c: keep VOICE_PS_PREFERRED in hold_voice_preference)
# + update bixi-ssgtzd to v5 (filters QRTR_PORT_CTRL noise) from Slot B root.
set -eu
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: slot=$SLOT (expected _b)"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT"
D_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-userspace-61/dmail
D_SHA=518e43ef3e80ca10342ca1166da73df98560dce170790ce61f2e9c381483615e
curl -fSL "$D_URL" -o "$ROOT/usr/bin/dmail.new"
echo "$D_SHA  $ROOT/usr/bin/dmail.new" | sha256sum -c -
[ -e "$ROOT/usr/bin/dmail.bak-pre61" ] || cp -a "$ROOT/usr/bin/dmail" "$ROOT/usr/bin/dmail.bak-pre61"
chmod 755 "$ROOT/usr/bin/dmail.new"
mv "$ROOT/usr/bin/dmail.new" "$ROOT/usr/bin/dmail"
echo "DMAIL_61_OK"
S_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-pfm-loader-v1/bixi-ssgtzd
S_SHA=7b8814c8d3cd73827f108976e43faa0c89dd9f8f2f599cce80e6992e2e2f5667
curl -fSL "$S_URL" -o "$ROOT/usr/local/bin/ssg.tmp"
echo "$S_SHA  $ROOT/usr/local/bin/ssg.tmp" | sha256sum -c -
chmod 755 "$ROOT/usr/local/bin/ssg.tmp"
mv "$ROOT/usr/local/bin/ssg.tmp" "$ROOT/usr/local/bin/ssg"
echo "SSG_V5_OK"
