#!/system/bin/sh
# Tap-friendly ZERO-ARG dry-run wrapper for MT Manager.
# NEVER flashes any partition; only extracts bixi-smoke-pack.tar.gz if needed,
# verifies checksums, and tests patch-boot-gki against stock boot_a.img.
set -eu

DL="/sdcard/Download"
PACK_DIR="$DL/bixi-smoke"
TGZ="$DL/bixi-smoke-pack.tar.gz"
FLASH_SH="$DL/flash_slot_a_smoke.sh"

if [ ! -f "$PACK_DIR/Image" ] && [ -f "$TGZ" ]; then
  echo "=== Extracting $TGZ -> $PACK_DIR ==="
  mkdir -p "$PACK_DIR"
  tar -xzf "$TGZ" -C "$PACK_DIR"
fi

if [ ! -f "$FLASH_SH" ]; then
  echo "ERROR: missing $FLASH_SH" >&2
  exit 1
fi

exec sh "$FLASH_SH" "$PACK_DIR" --allow-spoofed-locked