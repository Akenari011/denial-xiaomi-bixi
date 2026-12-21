#!/system/bin/sh
# Install open-source bixi modem & Goodix GF3626 QTEE userspace pieces:
#   - /usr/lib/dmail/modem-setup (with ipa_expected wait before starting modem)
#   - /usr/lib/phonewave-fingerprint/gf3626-qtee-worker (static aarch64)
#   - /usr/lib/systemd/system/gf3626-qtee-resident.service (enabled safely with ConditionPathExists)
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
W=/data/local/tmp/bixi-us53
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-userspace-53
MS_SHA=53d21b712f08945ba9d330987805ce21dcd7cb73527669ed91f524306e242672
WK_SHA=69d5d8aa6385319a4317ff075efbd856452c99792aa1c6eb9eb57857b0521913
SVC_SHA=1ea155ef4ab6946020a43fff2844d01ceaf002a9805b62f1a1078657d1c25650

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
rm -rf "$W"; mkdir -p "$W"

curl -fL "$BASE/modem-setup" -o "$W/modem-setup"
curl -fL "$BASE/gf3626-qtee-worker" -o "$W/gf3626-qtee-worker"
curl -fL "$BASE/gf3626-qtee-resident.service" -o "$W/gf3626-qtee-resident.service"
echo "$MS_SHA  $W/modem-setup" | sha256sum -c -
echo "$WK_SHA  $W/gf3626-qtee-worker" | sha256sum -c -
echo "$SVC_SHA  $W/gf3626-qtee-resident.service" | sha256sum -c -

# 1. Backup old modem-setup and install new one (waits for IPA before starting modem).
mkdir -p "$ROOT/usr/lib/dmail"
if [ -f "$ROOT/usr/lib/dmail/modem-setup" ] && [ ! -f "$ROOT/usr/lib/dmail/modem-setup.bak-pre53" ]; then
  cp -a "$ROOT/usr/lib/dmail/modem-setup" "$ROOT/usr/lib/dmail/modem-setup.bak-pre53"
fi
cp -f "$W/modem-setup" "$ROOT/usr/lib/dmail/modem-setup"
chown root:root "$ROOT/usr/lib/dmail/modem-setup"
chmod 755 "$ROOT/usr/lib/dmail/modem-setup"

# 2. Install gf3626-qtee-worker + systemd service.
mkdir -p "$ROOT/usr/lib/phonewave-fingerprint" "$ROOT/usr/lib/systemd/system" "$ROOT/etc/systemd/system/multi-user.target.wants"
cp -f "$W/gf3626-qtee-worker" "$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker"
chown root:root "$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker"
chmod 755 "$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker"
cp -f "$W/gf3626-qtee-resident.service" "$ROOT/usr/lib/systemd/system/gf3626-qtee-resident.service"
chown root:root "$ROOT/usr/lib/systemd/system/gf3626-qtee-resident.service"
chmod 644 "$ROOT/usr/lib/systemd/system/gf3626-qtee-resident.service"
ln -sfn /usr/lib/systemd/system/gf3626-qtee-resident.service "$ROOT/etc/systemd/system/multi-user.target.wants/gf3626-qtee-resident.service"

ls -l "$ROOT/usr/lib/dmail/modem-setup" "$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker" "$ROOT/usr/lib/systemd/system/gf3626-qtee-resident.service"
sync
umount "$ROOT"
rm -rf "$W"
echo "FP_MODEM_USERSPACE_OK"
