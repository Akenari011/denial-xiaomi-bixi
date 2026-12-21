#!/bin/sh
# Read-only diagnostic for bixi outer display (DSI-2 / ae96000), Goodix touch WL_OUTPUT,
# backlight levels, steinerd lid events, and deniald DSI-2 rendering.
# Works on Slot A directly OR on Slot B (mounts /dev/block/by-name/denial ro).
set -u

if [ -d /sys/class/backlight ] && command -v journalctl >/dev/null 2>&1; then
  echo "=== MODE: Slot A (live) ==="
  echo "=== udev WL_OUTPUT ==="
  for e in /dev/input/event*; do
    n=$(cat "/sys/class/input/${e##*/}/device/name" 2>/dev/null || true)
    case "$n" in
      *Goodix*|*synaptics*|*hinge*)
        echo "$e ($n):"
        udevadm info "$e" 2>/dev/null | grep -E "WL_OUTPUT|ID_INPUT" || true
        ;;
    esac
  done
  echo "=== backlight ==="
  for b in /sys/class/backlight/*; do
    [ -d "$b" ] && echo "$b: $(cat "$b/brightness" 2>/dev/null)/$(cat "$b/max_brightness" 2>/dev/null)"
  done
  echo "=== journal (DSI-2 / ae96000 / lid / touch / frame clock) ==="
  journalctl -b --no-pager 2>/dev/null | grep -E "DSI-2|ae96000|lid closed|lid open|lid bridge|Touch sampling|frame clock|refresh:|output_policy|Goodix|bixi hinge|pstore" | tail -n 80
  echo "=== pstore ==="
  ls -la /sys/fs/pstore 2>/dev/null || true
else
  echo "=== MODE: Slot B (offline rootfs) ==="
  [ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
  ROOT=/data/local/tmp/d
  OUT=/sdcard/Download/bixi_outer_diag.txt
  trap 'umount "$ROOT" 2>/dev/null || true' EXIT
  umount "$ROOT" 2>/dev/null || true
  mkdir -p "$ROOT" /sdcard/Download
  mount -t ext4 -o ro /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
  {
    echo "=== touch udev rule ==="
    ls -l "$ROOT/etc/udev/rules.d/70-bixi-touchscreen.rules" "$ROOT/usr/lib/udev/rules.d/70-bixi-touchscreen.rules" 2>&1 || true
    echo "=== logind bixi.conf ==="
    ls -l "$ROOT/etc/systemd/logind.conf.d/bixi.conf" 2>&1 || true
    echo "=== outputs.conf ==="
    cat "$ROOT/home/a/.local/state/denial/outputs.conf" 2>&1 || true
    echo "=== systemd-backlight saved ==="
    for f in "$ROOT/var/lib/systemd/backlight/"*; do [ -f "$f" ] && echo "$f: $(cat "$f")"; done
    echo "=== journal boot 0 (DSI-2 / ae96000 / lid / touch / frame clock) ==="
    chroot "$ROOT" /usr/bin/journalctl -b 0 --no-pager 2>&1 | grep -E "DSI-2|ae96000|lid closed|lid open|lid bridge|Touch sampling|frame clock|refresh:|output_policy|Goodix|bixi hinge" | tail -n 120
  } > "$OUT"
  echo "SAVED=$OUT ($(wc -c < "$OUT") bytes)"
  tail -n 20 "$OUT"
fi
echo "OUTER_DIAG_DONE"
