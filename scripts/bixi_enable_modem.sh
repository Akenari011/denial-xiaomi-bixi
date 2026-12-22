#!/system/bin/sh
# Diagnose and enable dmail.service on bixi (for bixi-modem-57).
# Only touches /etc/systemd/system/multi-user.target.wants/dmail.service (if dmail.service exists).
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

echo "=== binaries ==="
for b in /usr/bin/dmail /usr/bin/dmailctl /usr/bin/rmtfs /usr/bin/tqftpserv /usr/bin/qrtr-lookup /usr/lib/dmail/modem-setup; do
  [ -e "$ROOT$b" ] && ls -l "$ROOT$b" || echo "MISSING $b"
done

echo "=== systemd units ==="
for u in dmail.service rmtfs.service tqftpserv.service tqftpserv-stock.service; do
  for d in /usr/lib/systemd/system /etc/systemd/system; do
    [ -e "$ROOT$d/$u" ] && ls -l "$ROOT$d/$u" || true
  done
  [ -e "$ROOT/etc/systemd/system/multi-user.target.wants/$u" ] && echo "ENABLED $u" || echo "NOT_ENABLED $u"
done

echo "=== tail-units ==="
ls -la "$ROOT/usr/lib/phonewave/tail-units" 2>&1 || true
cat "$ROOT/usr/lib/phonewave/tail-units/dmail" 2>&1 || true

echo "=== phonewave-tail / dmail journal ==="
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true
chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | grep -iE "phonewave-tail|dmail|rmtfs|tqftp|modem-setup" | tail -n 30 || true
umount "$ROOT/sys" "$ROOT/proc" "$ROOT/dev" 2>/dev/null || true

echo "=== enable dmail.service if unit exists ==="
if [ -f "$ROOT/usr/lib/systemd/system/dmail.service" ]; then
  mkdir -p "$ROOT/etc/systemd/system/multi-user.target.wants"
  ln -sfn /usr/lib/systemd/system/dmail.service "$ROOT/etc/systemd/system/multi-user.target.wants/dmail.service"
  echo "LINKED dmail.service"
else
  echo "NO_DMAIL_UNIT_IN_USR_LIB"
fi
if [ -d "$ROOT/usr/lib/phonewave/tail-units" ] && [ ! -f "$ROOT/usr/lib/phonewave/tail-units/dmail" ]; then
  printf "modem=dmail\tmulti-user.target.wants\tdmail.service\n" > "$ROOT/usr/lib/phonewave/tail-units/dmail"
  echo "WROTE tail-units/dmail"
fi

sync
umount "$ROOT"
echo "ENABLE_MODEM_DONE"
