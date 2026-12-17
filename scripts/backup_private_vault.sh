#!/system/bin/sh
# Pure read-only local archive of Xiaomi MIX Flip 2 (bixi) proprietary firmware & calibration blobs.
# Keeps everything locally in /sdcard/Download/bixi-stage0/; NEVER upload to public GitHub.

set -u
OUT_DIR="/sdcard/Download/bixi-stage0"
ARCHIVE="$OUT_DIR/private-firmware-vault.tar.gz"
ERR_LOG="$OUT_DIR/vault.err"
mkdir -p "$OUT_DIR"

PATHS="
/vendor/firmware_mnt/image
/vendor/firmware
/odm/firmware
/vendor/bt_firmware
/vendor/modem_firmware
/vendor/etc/wifi
/vendor/etc/acdbdata
/odm/etc/acdbdata
/odm/etc/audio
/odm/etc/sensors
/mnt/vendor/persist/audio
"

: > "$ERR_LOG"
EXISTING=""
for p in $PATHS; do
  if [ -e "$p" ]; then
    EXISTING="$EXISTING $p"
  else
    echo "WARN: missing $p" >> "$ERR_LOG"
  fi
done
# Note: use -h to keep symlinked config files readable if needed? Wait, standard tar preserves symlinks.
tar -czf "$ARCHIVE" $EXISTING 2>"$ERR_LOG" || true
chmod 644 "$ARCHIVE" "$ERR_LOG" 2>/dev/null || true

echo "=== Archive result ==="
ls -lh "$ARCHIVE"
echo "=== File count inside archive ==="
tar -tzf "$ARCHIVE" 2>/dev/null | wc -l
echo "=== Warnings / errors (Removing leading / is normal) ==="
head -n 20 "$ERR_LOG"
