#!/system/bin/sh
set -u

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
echo '=== outputs.conf ==='
cat "$ROOT/home/a/.local/state/denial/outputs.conf" 2>/dev/null || echo MISSING
echo '=== backup files ==='
ls -l "$ROOT/home/a/.local/state/denial"/*.bak-* 2>/dev/null || true
echo '=== session.conf DENIAL_RUST_LOG ==='
grep -n 'DENIAL_RUST_LOG\|DENIAL_NO_VULKAN\|DENIAL_COMPOSER_CATCH_UP' "$ROOT/etc/denial/session.conf" 2>/dev/null || true
echo '=== session backup ==='
ls -l "$ROOT/etc/denial/session.conf.bak-"* 2>/dev/null || true
umount "$ROOT"
