#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
for T in sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target; do
  if [ -L "$ROOT/etc/systemd/system/$T" ]; then rm -f "$ROOT/etc/systemd/system/$T"; fi
done
sync
umount "$ROOT"
echo "SUSPEND_UNMASKED"
