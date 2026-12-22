#!/bin/sh
OUT=/sdcard/Download/bixi_batt_diag.txt
[ -d /sdcard/Download ] || OUT=/tmp/bixi_batt_diag.txt
{
  echo "=== $(date) ==="
  for d in /sys/class/power_supply/*; do
    echo "=== $d ==="
    for f in type status online present capacity current_now voltage_now power_now charge_type usb_type; do
      [ -r "$d/$f" ] && printf "%-14s %s\n" "$f:" "$(cat "$d/$f" 2>/dev/null)"
    done
  done
} > "$OUT" 2>&1
cat "$OUT"
echo "SAVED $OUT"
