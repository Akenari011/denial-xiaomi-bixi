#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

echo 'BEFORE:'
ls -ld "$ROOT/usr" "$ROOT/usr/lib" "$ROOT/etc/denial" 2>&1 || true
# The Denial package restore copied the build user's numeric uid/gid
# (1001, shown as radio on Android) onto /usr and /usr/lib.  Droidloom
# requires the GApps path and its ancestors to be root-owned.
chown -R root:root "$ROOT/usr"
if [ -d "$ROOT/etc/denial" ]; then chown -R root:root "$ROOT/etc/denial"; fi
echo 'AFTER:'
ls -ld "$ROOT/usr" "$ROOT/usr/lib" "$ROOT/usr/lib/droidloom" "$ROOT/etc/denial" 2>&1 || true
sync
umount "$ROOT"
echo "FIX_DROIDLOOM_OWNERSHIP_OK"
