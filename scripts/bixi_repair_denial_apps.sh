#!/system/bin/sh
set -eu

echo "REPAIR_SCRIPT_R204"
[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi-apps
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-denial-apps-r204
PKGS="denial-app-calls-2026.12.20.r204-1-aarch64.pkg.tar.zst denial-app-camera-2026.12.20.r204-1-aarch64.pkg.tar.zst denial-app-messages-2026.12.20.r204-1-aarch64.pkg.tar.zst denial-app-sensors-2026.12.20.r204-1-aarch64.pkg.tar.zst"
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W"
for P in $PKGS; do
  curl -fL "$BASE/$P" -o "$W/$P"
  echo "$P $(wc -c < "$W/$P") bytes"
done
rm -rf "$ROOT/tmp/bixi-apps"
mkdir -p "$ROOT/tmp/bixi-apps"
cp "$W"/*.pkg.tar.zst "$ROOT/tmp/bixi-apps/"
[ -x "$ROOT/usr/bin/tar" ] || { echo "NO_ROOTFS_TAR"; exit 1; }
chroot "$ROOT" /bin/sh -c '
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -eu
for f in /tmp/bixi-apps/*.pkg.tar.zst; do
  tar --zstd --no-same-owner -xf "$f" -C /
done
chown -R root:root /usr/lib/denial-apps
rm -rf /tmp/bixi-apps
echo "denial-apps after repair:"
ls -l /usr/lib/denial-apps
'
sync
umount "$ROOT"
rm -rf "$W"
echo "REPAIR_DENIAL_APPS_OK"
