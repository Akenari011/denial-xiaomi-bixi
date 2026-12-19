#!/system/bin/sh
# Tap-friendly ZERO-ARG dry-run wrapper for MT Manager.
# Extracts bixi-recovery-tool.tar.gz if needed, verifies checksums, and merges
# stock boot_a kernel into recovery_a inside /data/local/tmp (NEVER flashes anything).
set -eu

DL="/sdcard/Download"
DIR="$DL/bixi-recovery-tool"
TGZ="$DL/bixi-recovery-tool.tar.gz"
if [ -f "$TGZ" ]; then
  mkdir -p "$DIR"
  tar -xzf "$TGZ" -C "$DIR"
fi
exec /system/bin/sh "$DIR/flash_recovery_a_standalone.sh" "$DIR" --allow-spoofed-locked
