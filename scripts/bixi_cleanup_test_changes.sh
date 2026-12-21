#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

# Re-enable Droidloom for the user session.
W="$ROOT/home/a/.config/systemd/user/graphical-session.target.wants"
if [ -e "$W/droidloom.service.disabled-bixi" ] || [ -L "$W/droidloom.service.disabled-bixi" ]; then
  mv "$W/droidloom.service.disabled-bixi" "$W/droidloom.service"
  echo "DROIDLOOM_ENABLED"
fi

# Remove suspend masks added for the wake test.
for T in sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target; do
  if [ -L "$ROOT/etc/systemd/system/$T" ]; then rm -f "$ROOT/etc/systemd/system/$T"; echo "UNMASKED $T"; fi
done

# Remove the ath12k rebind test service.
rm -f "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-wifi-rebind.service"
rm -f "$ROOT/etc/systemd/system/bixi-wifi-rebind.service"
rm -f "$ROOT/usr/local/bin/bixi-wifi-rebind.sh"
echo "REBIND_SERVICE_REMOVED"

sync
umount "$ROOT"
echo "CLEANUP_TEST_CHANGES_OK"
