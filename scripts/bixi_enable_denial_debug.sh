#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
F="$ROOT/etc/denial/session.conf"
[ -f "$F.bak-debug" ] || cp -a "$F" "$F.bak-debug"
if ! grep -q '^export DENIAL_RUST_LOG=denial=debug,smithay=debug' "$F"; then
  printf '%s\n' 'export DENIAL_RUST_LOG=denial=debug,smithay=debug' >> "$F"
fi
sync
umount "$ROOT"
echo "DENIAL_DEBUG_ENABLED"
