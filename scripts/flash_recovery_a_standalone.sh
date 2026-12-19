#!/system/bin/sh
# Merge stock boot_a kernel into recovery_a (Skyward) locally on the phone so
# recovery_a becomes standalone (header v4 with embedded kernel + unsigned AVB footer).
# DEFAULT IS DRY-RUN. Only flashes recovery_a when --yes-flash-recovery-a is passed.
# NEVER touches recovery_b, boot_a, boot_b, init_boot_*, vbmeta*, dtbo*, vendor_boot*,
# abl*, xbl*, persist, TEE partitions, or userdata.
#
# Usage:
#   /system/bin/sh /sdcard/Download/bixi-recovery-tool/flash_recovery_a_standalone.sh [TOOL_DIR] [--recovery-src PATH] [--allow-spoofed-locked] [--yes-flash-recovery-a]
set -eu

TOOL_DIR="/sdcard/Download/bixi-recovery-tool"
if [ $# -gt 0 ]; then
  case "$1" in
    --*) ;;
    *)
      TOOL_DIR="$1"
      shift
      ;;
  esac
fi

MODE="dry-run"
ALLOW_SPOOFED_LOCKED=0
REC_SRC="/sdcard/Download/bixi-stage0/extra-backups/recovery_a.img"
BOOT_SRC="/sdcard/Download/bixi-stage0/private-backups/boot_a.img"
REC_B_BAK="/sdcard/Download/bixi-stage0/extra-backups/recovery_b.img"

while [ $# -gt 0 ]; do
  case "$1" in
    --yes-flash-recovery-a) MODE="flash" ;;
    --allow-spoofed-locked) ALLOW_SPOOFED_LOCKED=1 ;;
    --dry-run) MODE="dry-run" ;;
    --recovery-src)
      shift
      [ $# -gt 0 ] || { echo "ERROR: --recovery-src requires a path" >&2; exit 2; }
      REC_SRC="$1"
      ;;
    --boot-src)
      shift
      [ $# -gt 0 ] || { echo "ERROR: --boot-src requires a path" >&2; exit 2; }
      BOOT_SRC="$1"
      ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

EXPECTED_BOOT_SZ=100663296
EXPECTED_REC_SZ=104857600

die() { echo "ERROR: $*" >&2; exit 1; }

UID_NOW="$(id -u 2>/dev/null || echo 1)"
[ "$UID_NOW" = "0" ] || die "must run as root (uid=$UID_NOW)"

SLOT="$(getprop ro.boot.slot_suffix 2>/dev/null || true)"
[ "$SLOT" = "_b" ] || die "current slot is '$SLOT', expected '_b'. Refusing to run."

BL_STATE="$(getprop ro.boot.vbmeta.device_state 2>/dev/null || true)"
CMDLINE_STATE="$(tr ' ' '\n' < /proc/cmdline 2>/dev/null | grep '^androidboot.vbmeta.device_state=' | tail -n 1 || true)"
BOOTCFG_STATE="$(grep '^androidboot.vbmeta.device_state' /proc/bootconfig 2>/dev/null | tail -n 1 || true)"
echo "BL prop='$BL_STATE' cmdline='$CMDLINE_STATE' bootconfig='$BOOTCFG_STATE'"
if [ "$BL_STATE" != "unlocked" ]; then
  if [ "$ALLOW_SPOOFED_LOCKED" = "1" ]; then
    echo "WARN: ro.boot.vbmeta.device_state='$BL_STATE' (continuing due to --allow-spoofed-locked; ensure BL is truly unlocked!)"
  else
    case "$BOOTCFG_STATE" in
      *unlocked*)
        echo "INFO: bootconfig reports unlocked while prop is '$BL_STATE' (SukiSU/hide spoof); pass --allow-spoofed-locked if confirmed."
        ;;
    esac
    die "bootloader state prop is '$BL_STATE', expected 'unlocked'."
  fi
fi

BY_NAME=""
for d in /dev/block/bootdevice/by-name /dev/block/by-name; do
  [ -d "$d" ] && { BY_NAME="$d"; break; }
done
[ -n "$BY_NAME" ] || die "cannot find by-name partition directory"
RECOVERY_A="$BY_NAME/recovery_a"
[ -e "$RECOVERY_A" ] || die "missing $RECOVERY_A"
REC_BASE="$(basename "$RECOVERY_A")"
[ "$REC_BASE" = "recovery_a" ] || die "unexpected target partition '$REC_BASE'"

for f in merge-recovery-kernel flash_recovery_a_standalone.sh SHA256SUMS; do
  [ -f "$TOOL_DIR/$f" ] || die "missing $TOOL_DIR/$f"
done

echo "=== 1. Verifying downloaded open-source tool checksums ==="
(cd "$TOOL_DIR" && sha256sum -c SHA256SUMS)

echo "=== 2. Checking local stock backups ==="
[ -s "$BOOT_SRC" ] || die "missing boot source: $BOOT_SRC"
[ -s "$REC_SRC" ] || die "missing recovery source: $REC_SRC"
[ -s "$REC_B_BAK" ] || die "missing safety backup: $REC_B_BAK (run pretest_check.sh first)"

BOOT_SZ="$(wc -c < "$BOOT_SRC")"
REC_SZ="$(wc -c < "$REC_SRC")"
[ "$BOOT_SZ" = "$EXPECTED_BOOT_SZ" ] || die "boot source size $BOOT_SZ != $EXPECTED_BOOT_SZ"
[ "$REC_SZ" = "$EXPECTED_REC_SZ" ] || die "recovery source size $REC_SZ != $EXPECTED_REC_SZ"
echo "OK: boot_a source ($BOOT_SZ B), recovery source ($REC_SZ B), recovery_b backup present"

WORK="/data/local/tmp/bixi-rec-work"
rm -rf "$WORK"
mkdir -p "$WORK"
cp "$TOOL_DIR/merge-recovery-kernel" "$WORK/merge-recovery-kernel"
chmod 755 "$WORK/merge-recovery-kernel"

OUT_IMG="$WORK/recovery_a-standalone.img"
echo "=== 3. Merging stock boot_a kernel into recovery_a locally ==="
"$WORK/merge-recovery-kernel" "$BOOT_SRC" "$REC_SRC" "$OUT_IMG"
OUT_SZ="$(wc -c < "$OUT_IMG")"
[ "$OUT_SZ" = "$EXPECTED_REC_SZ" ] || die "output recovery size $OUT_SZ != $EXPECTED_REC_SZ"
EXPECT_SHA="$(sha256sum "$OUT_IMG" | awk '{print $1}')"
echo "recovery_a-standalone.img sha256=$EXPECT_SHA"

if [ "$MODE" != "flash" ]; then
  echo ""
  echo "=== DRY-RUN OK (nothing flashed) ==="
  echo "To actually flash ONLY recovery_a (recovery_b UNTOUCHED), re-run with:"
  echo "  /system/bin/sh $0 $TOOL_DIR --yes-flash-recovery-a --allow-spoofed-locked"
  exit 0
fi

echo "=== 4. Flashing ONLY recovery_a (recovery_b, boot_*, init_boot_*, vbmeta* UNTOUCHED) ==="
if command -v blockdev >/dev/null 2>&1; then
  RO_FLAG="$(blockdev --getro "$RECOVERY_A" 2>/dev/null || echo unknown)"
  echo "recovery_a getro=$RO_FLAG"
  if [ "$RO_FLAG" = "1" ]; then
    blockdev --setrw "$RECOVERY_A" || die "failed to clear read-only flag on $RECOVERY_A"
  fi
fi
dd if="$OUT_IMG" of="$RECOVERY_A" bs=1048576
sync

echo "=== 5. Readback SHA-256 verification ==="
ACTUAL_SHA="$(dd if="$RECOVERY_A" bs=1048576 count=100 2>/dev/null | sha256sum | awk '{print $1}')"
echo "recovery_a readback sha256=$ACTUAL_SHA"
[ "$ACTUAL_SHA" = "$EXPECT_SHA" ] || die "recovery_a readback mismatch!"

echo ""
echo "=== SUCCESS: standalone recovery_a flashed & verified ==="
echo "recovery_b, boot_a, boot_b, init_boot_*, and vbmeta* were NOT modified."
echo "Next: test booting Slot A with smoke-devices-4, then test Vol Up + Power -> Skyward!"
echo "If SM8750 ABL ignores embedded kernel on recovery_a, Fastboot still switches back to Slot B."
