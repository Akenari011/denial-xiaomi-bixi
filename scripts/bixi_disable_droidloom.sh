#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
L="$ROOT/home/a/.config/systemd/user/graphical-session.target.wants/droidloom.service"
if [ -L "$L" ] || [ -e "$L" ]; then
  mv "$L" "$L.disabled-bixi"
  echo "DROIDLOOM_DISABLED"
else
  echo "DROIDLOOM_ALREADY_DISABLED"
fi
sync
umount "$ROOT"
