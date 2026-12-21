#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
W=/data/local/tmp/steinerd-sensors
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-sensors-d78bc2c
STEINERD_SHA=5c681b7a4728543db18f4cfc23cd46fd499cdc54ad4ef6efdaf2748cab3b4926
STEINERCTL_SHA=4ba9379f6490a0ca4ba5c727afe164d42a26d7779cb144bcce6f15651c1df31b
CHECK_SHA=c151e0cfcb7078c15d8efa9bc00a203ee4112605c955ae67e3d3fd9119c350df
UNIT_SHA=1e52676e7b7a5c43baf07c75ebfce22b825782e6f0b123833843a11a6636b18a

trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
[ -f "$ROOT/usr/bin/steinerd" ] || { echo "NO_STEINERD"; exit 1; }
[ -f "$ROOT/usr/bin/steinerctl" ] || { echo "NO_STEINERCTL"; exit 1; }

rm -rf "$W"; mkdir -p "$W"
for f in steinerd steinerctl bixi-sensor-check.sh bixi-sensor-check.service; do curl -fL "$BASE/$f" -o "$W/$f"; done
echo "$STEINERD_SHA  $W/steinerd" | sha256sum -c -
echo "$STEINERCTL_SHA  $W/steinerctl" | sha256sum -c -
echo "$CHECK_SHA  $W/bixi-sensor-check.sh" | sha256sum -c -
echo "$UNIT_SHA  $W/bixi-sensor-check.service" | sha256sum -c -

for f in /usr/bin/steinerd /usr/bin/steinerctl; do
  if [ ! -f "$ROOT$f.bak-pre-sensors" ]; then cp -a "$ROOT$f" "$ROOT$f.bak-pre-sensors"; fi
done
cp "$W/steinerd" "$ROOT/usr/bin/steinerd.new" && chmod 755 "$ROOT/usr/bin/steinerd.new" && mv "$ROOT/usr/bin/steinerd.new" "$ROOT/usr/bin/steinerd"
cp "$W/steinerctl" "$ROOT/usr/bin/steinerctl.new" && chmod 755 "$ROOT/usr/bin/steinerctl.new" && mv "$ROOT/usr/bin/steinerctl.new" "$ROOT/usr/bin/steinerctl"
echo "$STEINERD_SHA  $ROOT/usr/bin/steinerd" | sha256sum -c -
echo "$STEINERCTL_SHA  $ROOT/usr/bin/steinerctl" | sha256sum -c -

mkdir -p "$ROOT/usr/local/bin" "$ROOT/etc/systemd/system/multi-user.target.wants"
cp "$W/bixi-sensor-check.sh" "$ROOT/usr/local/bin/bixi-sensor-check.sh" && chmod 755 "$ROOT/usr/local/bin/bixi-sensor-check.sh"
cp "$W/bixi-sensor-check.service" "$ROOT/etc/systemd/system/bixi-sensor-check.service" && chmod 644 "$ROOT/etc/systemd/system/bixi-sensor-check.service"
ln -sf /etc/systemd/system/bixi-sensor-check.service "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-sensor-check.service"
rm -f "$ROOT/var/log/bixi-sensor-check.txt"
rm -f "$ROOT/etc/systemd/system/bixi-sensor-probe.service" "$ROOT/usr/local/bin/bixi-sensor-probe.sh"

sync
umount "$ROOT"
rm -rf "$W"
echo "INSTALL_SENSORS_UPDATE_OK"
