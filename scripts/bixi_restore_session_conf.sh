#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
F="$ROOT/etc/denial/session.conf"
if [ -f "$F.bak-catchup" ]; then
  cp -a "$F.bak-catchup" "$F"
  rm -f "$F.bak-catchup"
  echo "RESTORE_SESSION_CONF_OK"
else
  if grep -q '^export DENIAL_COMPOSER_CATCH_UP=redraw' "$F" 2>/dev/null; then
    grep -v '^export DENIAL_COMPOSER_CATCH_UP=redraw' "$F" > "$F.tmp" && mv "$F.tmp" "$F"
    echo "RESTORE_SESSION_CONF_OK"
  else
    echo "ALREADY_DEFAULT"
  fi
fi
sync
umount "$ROOT"
