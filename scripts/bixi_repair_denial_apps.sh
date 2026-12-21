#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
if [ ! -x "$ROOT/usr/bin/pacman" ]; then echo "NO_PACMAN"; exit 1; fi
chroot "$ROOT" /bin/sh -c '
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
set -eu
pkgs=$(pacman -Qq 2>/dev/null | grep "^denial-app-" || true)
if [ -z "$pkgs" ]; then echo NO_DENIAL_APP_PACKAGES; exit 0; fi
echo "installed denial app packages:"
echo "$pkgs"
echo "reinstalling from the configured Denial repository..."
pacman -S --noconfirm --needed --ignore denial --ignore denial-flutter-engine --ignore denial-session $pkgs
echo "denial-apps after repair:"
ls -l /usr/lib/denial-apps || true
'
sync
umount "$ROOT"
echo "REPAIR_DENIAL_APPS_OK"
