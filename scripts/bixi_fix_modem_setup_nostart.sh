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

SRC="$MS"
[ -f "${MS}.bak-nostart" ] && SRC="${MS}.bak-nostart"

while IFS= read -r line; do
  case "$line" in
    *"== crashed"*|*"= crashed"*)
      printf "%s\n" "$line"
      cat <<'PATCH_EOF'
	touch /run/bixi-modem-crashed
	echo stop > "$mss/state"
	echo "modem-setup: bixi: modem crashed; refusing restart to prevent SoC reset" >&2
	exit 1
fi
if [[ -e /run/bixi-modem-crashed ]]; then
	echo "modem-setup: bixi: modem crashed this boot; reboot to restore cellular" >&2
	exit 1
PATCH_EOF
      skip=1
      ;;
    fi)
      if [ "${skip:-0}" = "1" ]; then
        printf "fi\n"
        skip=0
      else
        printf "%s\n" "$line"
      fi
      ;;
    *)
      if [ "${skip:-0}" != "1" ]; then
        printf "%s\n" "$line"
      fi
      ;;
  esac
done < "$SRC" > "${MS}.tmp"

if ! grep -q "bixi-modem-crashed" "${MS}.tmp"; then
  rm -f "${MS}.tmp"
  echo "PATCH_PATTERN_NOT_FOUND — printing crashed/start lines:"
  grep -n -C 3 -E "crashed|start >|recovery" "$SRC" || true
  exit 1
fi

mv "${MS}.tmp" "$MS"
chmod 755 "$MS"
echo "PATCHED_MODEM_SETUP_OK"
grep -n -C 4 "bixi-modem-crashed" "$MS"
