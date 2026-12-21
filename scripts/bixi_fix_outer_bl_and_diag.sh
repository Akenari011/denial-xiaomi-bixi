#!/system/bin/sh
# 1. Lower outer display (ae96000 / DSI-2) saved systemd-backlight from 16383 to 2000.
# 2. Fix journalctl invocation (-D /var/log/journal) and save DSI-2/touch/lid/perf logs
#    to /sdcard/Download/bixi_outer_diag.txt.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_outer_diag.txt
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT" /sdcard/Download
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

BL_SEC="$ROOT/var/lib/systemd/backlight/platform-ae96000.dsi:backlight:ae96000.dsi.0"
if [ -f "$BL_SEC" ]; then
  echo "backlight ae96000 BEFORE=$(cat "$BL_SEC")"
  printf "%s\n" 2000 > "$BL_SEC"
  echo "backlight ae96000 AFTER=$(cat "$BL_SEC")"
fi
sync

{
  echo "=== list-boots ==="
  timeout 15 chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager 2>&1 || true
  echo "=== outputs.conf ==="
  cat "$ROOT/home/a/.local/state/denial/outputs.conf" 2>&1 || true
  for B in 0 -1 -2; do
    echo "=== boot $B: DSI-2 / ae96000 / Goodix / lid / perf ==="
    timeout 30 chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$B" -o short-precise --no-pager 2>&1 | grep -iE "DSI-2|ae96000|Goodix|synaptics_tcm|lid closed|lid open|lid bridge|output_policy|allocated output pool|refresh:|frame clock|Touch sampling|kickoff|dpu_encoder|dsc|bixi_sec|WARN|ERROR|panel-xiaomi" | tail -n 300 || true
  done
} > "$OUT"

umount "$ROOT"
echo "SAVED=$OUT ($(wc -c < "$OUT") bytes)"
echo "OUTER_BL_FIXED_AND_DIAG_SAVED"
