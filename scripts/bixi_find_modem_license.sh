#!/system/bin/sh
# Read-only search on Slot B HyperOS for Smart Transmit / rtsar / modem license files
# and stock tftp_server / rfs layout.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
OUT=/sdcard/Download/bixi_modem_license_diag.txt

{
  echo "=== stock rfs / tftp / rmt_storage processes ==="
  ps -A -o PID,NAME,ARGS 2>/dev/null | grep -iE 'tftp|rmt_storage|rfs|modem|qmi|sar|license|qcril' || true

  echo "=== /mnt/vendor/persist/rfs (full tree) ==="
  find /mnt/vendor/persist/rfs -maxdepth 6 -ls 2>/dev/null | head -n 120 || true

  echo "=== /mnt/vendor/persist license / sar / modem / qtee hits ==="
  find /mnt/vendor/persist -maxdepth 5 -iname '*lic*' -o -iname '*sar*' -o -iname '*tx*' -o -iname '*smart*' -o -iname '*mpss*' -o -iname '*modem*' 2>/dev/null | head -n 80 || true

  echo "=== /vendor/firmware_mnt/image top-level & license/sar hits ==="
  find /vendor/firmware_mnt/image -maxdepth 4 \( -iname '*lic*' -o -iname '*sar*' -o -iname '*smart*' -o -iname '*qsee*' -o -iname '*mcfg*' \) 2>/dev/null | head -n 80 || true

  echo "=== /vendor/modem_firmware /vendor/rfs /odm license/sar/rfs hits ==="
  find /vendor/rfs /vendor/etc /odm/etc -maxdepth 5 \( -iname '*lic*' -o -iname '*sar*' -o -iname '*smart*' -o -iname '*tftp*' -o -iname '*rfs*' \) 2>/dev/null | head -n 80 || true

  echo "=== getprop smart/sar/modem/rfs/tftp ==="
  getprop 2>/dev/null | grep -iE 'rtsar|smart|sar|rfs|tftp|license|modem' | head -n 80 || true

  echo "=== /vendor/firmware_mnt/image/modem_pr/mcfg/configs/mcfg_sw/generic/China ==="
  find /vendor/firmware_mnt/image/modem_pr -maxdepth 6 -iname '*China*' -o -iname '*Unicom*' -o -iname '*CU*' 2>/dev/null | head -n 40 || true
} > "$OUT" 2>&1

ls -lh "$OUT"
echo "LICENSE_DIAG_OK"
