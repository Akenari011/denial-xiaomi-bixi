#!/system/bin/sh
# Patch /usr/lib/dmail/modem-setup on Denial rootfs so that after a modem crash
# (e.g. Smart Transmit License Check Failure), modem-setup stops the modem cleanly
# and sets /run/bixi-modem-crashed instead of executing 'echo start > state' (which
# triggers an instant SM8750 SoC hardware reset on second modem boot).
# Backs up original to /usr/lib/dmail/modem-setup.bak-nostart. Never touches Slot B.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }

MS="$ROOT/usr/lib/dmail/modem-setup"
[ -f "$MS" ] || { echo "MISSING $MS"; exit 1; }

if grep -q "bixi-modem-crashed" "$MS"; then
  echo "ALREADY_PATCHED"
  exit 0
fi

if [ ! -f "${MS}.bak-nostart" ]; then
  cp -a "$MS" "${MS}.bak-nostart"
  echo "BACKUP=${MS}.bak-nostart"
fi

awk '
  /^if [[ $(<"$mss/state") == crashed ]]; then$/ {
    print
    print "\ttouch /run/bixi-modem-crashed"
    print "\techo stop > \"$mss/state\""
    print "\techo \"modem-setup: bixi: modem crashed; refusing restart to prevent SoC reset\" >&2"
    print "\texit 1"
    skip=1
    next
  }
  skip && /^fi$/ {
    print
    print "if [[ -e /run/bixi-modem-crashed ]]; then"
    print "\techo \"modem-setup: bixi: modem crashed this boot; reboot to restore cellular\" >&2"
    print "\texit 1"
    print "fi"
    skip=0
    next
  }
  !skip { print }
' "$MS" > "${MS}.tmp"

grep -q "bixi-modem-crashed" "${MS}.tmp" || { rm -f "${MS}.tmp"; echo "PATCH_PATTERN_NOT_FOUND"; exit 1; }
mv "${MS}.tmp" "$MS"
chmod 755 "$MS"
echo "PATCHED_MODEM_SETUP_OK"
grep -n -C 5 "bixi-modem-crashed" "$MS"
