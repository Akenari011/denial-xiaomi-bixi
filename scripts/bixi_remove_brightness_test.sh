#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-brightness-test.service"
rm -f "$ROOT/etc/systemd/system/bixi-brightness-test.service"
rm -f "$ROOT/usr/local/bin/bixi-brightness-test.sh"
sync
umount "$ROOT"
echo "REMOVE_BRIGHTNESS_TEST_OK"
