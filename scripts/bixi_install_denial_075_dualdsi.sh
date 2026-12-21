#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/denial075
DENIAL_SHA=0fe8d2d97df23575b8dbfc583e541589ad2826c8cf9f7a0354909d26d8dc4e9a
ENGINE_SHA=35aeb903a318bced328865d789692af847713b8ff1cd0919686ddfca6aacd67e
DENIALD_SHA=1fc3c475351da74303d8e47cc2b1cd7851b0356c68d69209fc782cc779ca002b
DENIALD_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-deniald-6099b81/deniald

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

command -v chroot >/dev/null 2>&1 || { echo "NO_CHROOT"; exit 1; }
[ -x "$ROOT/usr/bin/tar" ] || { echo "NO_ROOTFS_TAR"; exit 1; }
[ -x "$ROOT/usr/bin/zstd" ] || { echo "NO_ROOTFS_ZSTD"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
curl -fL "https://github.com/denialwm/denial/releases/download/v0.7.5/denial-0.7.5-1-aarch64.pkg.tar.zst" -o "$W/denial.pkg.tar.zst"
curl -fL "https://github.com/denialwm/denial/releases/download/v0.7.5/denial-flutter-engine-1.0.7.5-1-aarch64.pkg.tar.zst" -o "$W/engine.pkg.tar.zst"
curl -fL "$DENIALD_URL" -o "$W/deniald-custom"
echo "$DENIAL_SHA  $W/denial.pkg.tar.zst" | sha256sum -c -
echo "$ENGINE_SHA  $W/engine.pkg.tar.zst" | sha256sum -c -
echo "$DENIALD_SHA  $W/deniald-custom" | sha256sum -c -

mkdir -p "$ROOT/tmp/denial075"
cp "$W/denial.pkg.tar.zst" "$W/engine.pkg.tar.zst" "$W/deniald-custom" "$ROOT/tmp/denial075/"

SH=/bin/sh
[ -x "$ROOT$SH" ] || SH=/usr/bin/bash
chroot "$ROOT" "$SH" -c '
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -eu
rm -rf /tmp/denial075/stage
mkdir -p /tmp/denial075/stage
tar --zstd -xf /tmp/denial075/denial.pkg.tar.zst -C /tmp/denial075/stage
tar --zstd -xf /tmp/denial075/engine.pkg.tar.zst -C /tmp/denial075/stage
test -f /tmp/denial075/stage/usr/bin/deniald
test -f /tmp/denial075/stage/usr/lib/denial/flutter/lib/libapp.so
test -f /tmp/denial075/stage/usr/lib/denial/flutter/lib/libflutter_engine.so
rm -rf /usr/lib/denial /usr/lib/denial-apps /usr/share/denial
rm -f /usr/bin/deniald /usr/bin/denial-session /usr/bin/denialctl /usr/bin/denial-portal /usr/bin/denial-settings /usr/bin/denial-polkit-agent
cp -a /tmp/denial075/stage/usr/. /usr/
chown -R root:root /usr
cp -an /tmp/denial075/stage/etc/. /etc/ 2>/dev/null || true
install -m 755 /tmp/denial075/deniald-custom /usr/bin/deniald
rm -f /usr/lib/elogind/system-sleep/denial-suspend-mode
rm -rf /tmp/denial075
'

echo "$DENIALD_SHA  $ROOT/usr/bin/deniald" | sha256sum -c -
echo "835297c210e7c8d5a339b30a9330a1c60254f261999337e36e1039008ebd372d  $ROOT/usr/lib/denial/flutter/lib/libapp.so" | sha256sum -c -
echo "6a0bb2cc6e83f5472a35ac84f27ee334d21ea323b4587719ec96dc3f2e330cd2  $ROOT/usr/lib/denial/flutter/lib/libflutter_engine.so" | sha256sum -c -

for F in "$ROOT/home/a/.local/state/denial/outputs.conf" "$ROOT/etc/denial/outputs.conf"; do
  mkdir -p "$(dirname "$F")"
  if [ -f "$F" ] && [ ! -f "$F.bak-0614" ]; then cp -a "$F" "$F.bak-0614"; fi
  printf 'DSI-1=0,0\nDSI-2=0,0\nprimary=DSI-1\n' > "$F"
  chmod 644 "$F"
  chown 1000:1000 "$F" 2>/dev/null || true
done

sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_075_DUALDSI_OK"
