#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_lid_diag.txt

trap 'umount "$ROOT/sys" 2>/dev/null || true; umount "$ROOT/proc" 2>/dev/null || true; umount "$ROOT/dev" 2>/dev/null || true; umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true

: > "$OUT"
echo "=== hashes ===" >> "$OUT"
sha256sum "$ROOT/usr/bin/deniald" "$ROOT/usr/bin/steinerd" "$ROOT/usr/lib/systemd/system/steinerd.service" "$ROOT/usr/bin/hexagonrpcd" "$ROOT/usr/lib/libhexagonrpc.so.0.5" "$ROOT/usr/lib/hexagonrpcd/stock-sensors" "$ROOT/usr/bin/hexagonrpcd.bak-pre-odm" "$ROOT/usr/lib/libhexagonrpc.so.0.5.bak-pre-odm" "$ROOT/usr/lib/hexagonrpcd/stock-sensors.bak-pre-odm" >> "$OUT" 2>&1 || true
echo "=== steinerd.service ===" >> "$OUT"
cat "$ROOT/usr/lib/systemd/system/steinerd.service" >> "$OUT" 2>/dev/null || true
echo "=== uinput module / modules-load ===" >> "$OUT"
ls "$ROOT"/usr/lib/modules/*/kernel/drivers/input/misc/uinput.ko* >> "$OUT" 2>&1 || echo "NO_UINPUT_MODULE_IN_ROOTFS" >> "$OUT"
cat "$ROOT/etc/modules-load.d/uinput.conf" >> "$OUT" 2>/dev/null || echo "NO_UINPUT_CONF" >> "$OUT"
echo "=== session.conf tail ===" >> "$OUT"
tail -n 20 "$ROOT/etc/denial/session.conf" >> "$OUT" 2>&1 || true
echo "=== probe files ===" >> "$OUT"
ls -l "$ROOT/usr/local/bin/bixi-sensor-probe.sh" "$ROOT/etc/systemd/system/bixi-sensor-probe.service" "$ROOT/etc/systemd/system/multi-user.target.wants/bixi-sensor-probe.service" "$ROOT/var/log/bixi-sensor-probe.txt" >> "$OUT" 2>&1 || true
echo "--- installed probe script ---" >> "$OUT"
cat "$ROOT/usr/local/bin/bixi-sensor-probe.sh" >> "$OUT" 2>&1 || true
echo "--- probe service unit ---" >> "$OUT"
cat "$ROOT/etc/systemd/system/bixi-sensor-probe.service" >> "$OUT" 2>&1 || true
echo "=== sensor probe (from /var/log/bixi-sensor-probe.txt) ===" >> "$OUT"
cat "$ROOT/var/log/bixi-sensor-probe.txt" >> "$OUT" 2>/dev/null || echo "NO_SENSOR_PROBE_FILE" >> "$OUT"
echo "=== sensor check ===" >> "$OUT"
cat "$ROOT/var/log/bixi-sensor-check.txt" >> "$OUT" 2>&1 || echo "NO_SENSOR_CHECK_FILE" >> "$OUT"
echo "=== input log ===" >> "$OUT"
tail -n 400 "$ROOT/var/log/bixi-input.log" >> "$OUT" 2>&1 || echo NO_INPUT_LOG >> "$OUT"
echo "=== logind.conf ===" >> "$OUT"
grep -vE "^#|^$" "$ROOT/etc/systemd/logind.conf" >> "$OUT" 2>&1 || true
echo "=== screenshots ===" >> "$OUT"
ls -lt "$ROOT/home/a/Pictures/Screenshots"/Screenshot-*.png >> "$OUT" 2>&1 | head -n 10 || true
echo "=== outputs.conf ===" >> "$OUT"
cat "$ROOT/home/a/.local/state/denial/outputs.conf" >> "$OUT" 2>/dev/null || true
echo "=== services inventory ===" >> "$OUT"
for f in /usr/bin/dmail /usr/lib/dmail/modem-setup /etc/dmail/device.toml /usr/bin/fprintd /usr/bin/gf3626-qtee-worker /usr/bin/gf3626-worker /usr/lib/fingerprint-phonewave /usr/local/bin/bixi-sensor-check.sh /etc/systemd/system/bixi-sensor-check.service /etc/systemd/system/dmail.service /etc/systemd/system/fprintd.service /etc/systemd/system/gf3626-qtee-resident.service /etc/systemd/system/steinerd.service; do
  ls -l "$ROOT$f" >> "$OUT" 2>&1 || echo "MISSING $f" >> "$OUT"
done
echo "--- modem-setup ipa wait ---" >> "$OUT"
grep -n 'ipa_expected\|IPA is not up' "$ROOT/usr/lib/dmail/modem-setup" >> "$OUT" 2>&1 || true
echo "--- rootfs modules releases ---" >> "$OUT"
ls "$ROOT/usr/lib/modules" >> "$OUT" 2>&1 || true
echo "--- rootfs packages (phone/sensor/fp) ---" >> "$OUT"
timeout 20 chroot "$ROOT" /usr/bin/pacman -Q 2>/dev/null | grep -iE 'dmail|fingerprint|fprint|phonewave|sensor|steinerd|hexagon|qcomtee|modem' >> "$OUT" || echo 'PACMAN_QUERY_FAILED' >> "$OUT"

echo "=== boots ===" >> "$OUT"
if [ -x "$ROOT/usr/bin/journalctl" ]; then
  timeout 15 chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager >> "$OUT" 2>&1 || echo "JOURNALCTL_LIST_FAILED" >> "$OUT"
  echo "=== journal (latest boots, timestamps) ===" >> "$OUT"
  echo "=== per-boot userspace journal 0/-1/-2 ===" >> "$OUT"
  for B in 0 -1 -2; do
    echo "--- boot $B ---" >> "$OUT"
    timeout 30 chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B" -o short-precise --no-pager 2>&1 | grep -iE 'denial-session|deniald|steinerd|hexagonrpcd|stock-sensors|systemd-logind|power key|wake|DPMS|output_policy|GBM|session exited|Started Denial|Failed to start Denial|suspend|resume|lid' | tail -n 1500 >> "$OUT" || true
  done
  timeout 60 chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -o short-precise --no-pager 2>&1 | grep -iE 'Linux version|steinerd|lid |uinput|hinge|flip|panel-xiaomi|msm_dsi|dsi_|dpu_|drm|deniald|DSI-1|DSI-2|LidClosed|wake|DPMS|lock_frame|flutter|suspend|resume|watchdog|panic|Oops|BUG|boot stream|stock-sensors|hexagonrpcd|sns_oem|sns_flip|/odm/|bixi-sensor-probe|bixi-sensor-check|bixi-brightness-test|steinerctl|sh:.*sensor' | tail -n 6000 >> "$OUT" || true
else
  echo "NO_JOURNALCTL; falling back to strings" >> "$OUT"
  for J in $(ls -t "$ROOT"/var/log/journal/*/*.journal* 2>/dev/null | head -n 8); do
    echo "----- $J -----" >> "$OUT"
    strings "$J" | grep -iE 'steiner|lid|uinput|hinge|flip|panel-xiaomi|msm_dsi|dsi_|dpu_|deniald|wake|DPMS|lock_frame|flutter|suspend|resume|watchdog|boot stream' | tail -n 1000 >> "$OUT" || true
  done
fi

umount "$ROOT/sys" 2>/dev/null || true
umount "$ROOT/proc" 2>/dev/null || true
umount "$ROOT/dev" 2>/dev/null || true
umount "$ROOT"
ls -lh "$OUT"
echo "LID_DIAG_OK"
