#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/denial0614
IMG_SHA=e8bbad0f7f5c3a4348123793fa57242e490389c318e2df85265420bbe297c1bd
ENG_SHA=46ddd8092d55389c825555e6fc0b5223e4695ad7f2b198848e57800c2bc94eb7

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

command -v chroot >/dev/null 2>&1 || { echo "NO_CHROOT"; exit 1; }
[ -x "$ROOT/usr/bin/tar" ] || { echo "NO_ROOTFS_TAR"; exit 1; }
[ -x "$ROOT/usr/bin/zstd" ] || { echo "NO_ROOTFS_ZSTD"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "https://github.com/denialwm/denial/releases/download/v0.6.14/denial-0.6.14-1-aarch64.pkg.tar.zst" -o "$W/denial.pkg.tar.zst"
curl -fL "https://github.com/denialwm/denial/releases/download/v0.6.14/denial-flutter-engine-1.0.6.14-1-aarch64.pkg.tar.zst" -o "$W/engine.pkg.tar.zst"
echo "$IMG_SHA  $W/denial.pkg.tar.zst" | sha256sum -c -
echo "$ENG_SHA  $W/engine.pkg.tar.zst" | sha256sum -c -

mkdir -p "$ROOT/tmp/denial0614"
cp "$W/denial.pkg.tar.zst" "$W/engine.pkg.tar.zst" "$ROOT/tmp/denial0614/"

SH=/bin/sh
[ -x "$ROOT$SH" ] || SH=/usr/bin/bash
chroot "$ROOT" "$SH" -c '
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -eu
rm -rf /tmp/denial0614/stage
mkdir -p /tmp/denial0614/stage
tar --zstd -xf /tmp/denial0614/denial.pkg.tar.zst -C /tmp/denial0614/stage
tar --zstd -xf /tmp/denial0614/engine.pkg.tar.zst -C /tmp/denial0614/stage
test -f /tmp/denial0614/stage/usr/bin/deniald
test -f /tmp/denial0614/stage/usr/lib/denial/flutter/lib/libapp.so
test -f /tmp/denial0614/stage/usr/lib/denial/flutter/lib/libflutter_engine.so
rm -rf /usr/lib/denial /usr/lib/denial-apps /usr/share/denial
rm -f /usr/bin/deniald /usr/bin/denial-session /usr/bin/denialctl /usr/bin/denial-portal /usr/bin/denial-settings /usr/bin/denial-polkit-agent
cp -a /tmp/denial0614/stage/usr/. /usr/
# Package tar entries can carry the build user numeric uid/gid (1001).
# /usr and /usr/lib must stay root-owned: Droidloom rejects GApps paths
# whose ancestors are not root-owned.
chown -R root:root /usr
cp -an /tmp/denial0614/stage/etc/. /etc/ 2>/dev/null || true
rm -f /usr/lib/elogind/system-sleep/denial-suspend-mode
rm -rf /tmp/denial0614
'

echo "69596dbee58d68a0e9f17fd3f7223f42652387bb2fe8c1c0eb7e21516529b20c  $ROOT/usr/bin/deniald" | sha256sum -c -
echo "e6f010d5832ef07fd865e515d1784ac780871d41819e2636681bf620839e1fbc  $ROOT/usr/lib/denial/flutter/lib/libapp.so" | sha256sum -c -
echo "41a56e2d662d240fe0ca28a57ff0e1c6ab13296d700a37f16f555d274e5e5b96  $ROOT/usr/lib/denial/flutter/lib/libflutter_engine.so" | sha256sum -c -

ls -l "$ROOT/usr/bin/deniald" "$ROOT/usr/bin/denial-settings" "$ROOT/usr/bin/denial-polkit-agent" 2>&1 || true
for F in "$ROOT/home/a/.local/state/denial/outputs.conf" "$ROOT/etc/denial/outputs.conf"; do
  if [ -f "$F.bak-0614" ]; then cp -a "$F.bak-0614" "$F"; fi
done
sync
umount "$ROOT"
rm -rf "$W"
echo "RESTORE_OK"
