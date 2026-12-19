#!/system/bin/sh
# Build boot-bixi-smoke.img locally on the phone using stock boot_a as template,
# verify SHA-256 checksums, and (ONLY with --yes-flash-slot-a) flash boot_a and
# init_boot_a. NEVER touches Slot _b, recovery_*, vbmeta*, dtbo*, vendor_boot*,
# abl*, xbl*, persist, or userdata.
#
# Usage:
#   su -c sh /sdcard/Download/flash_slot_a_smoke.sh /sdcard/Download/bixi-smoke [--allow-spoofed-locked]
#   su -c sh /sdcard/Download/flash_slot_a_smoke.sh /sdcard/Download/bixi-smoke --yes-flash-slot-a [--allow-spoofed-locked]
set -eu

PACK_DIR="/sdcard/Download/bixi-smoke"
if [ $# -gt 0 ]; then
  case "$1" in
    --*) ;;
    *)
      PACK_DIR="$1"
      shift
      ;;
  esac
fi
MODE="dry-run"
ALLOW_SPOOFED_LOCKED=0
for arg in "$@"; do
  case "$arg" in
    --yes-flash-slot-a) MODE="flash" ;;
    --allow-spoofed-locked) ALLOW_SPOOFED_LOCKED=1 ;;
    --dry-run) MODE="dry-run" ;;
    *) echo "Unknown option: $arg" >&2; exit 2 ;;
  esac
done
BACKUP_DIR="/sdcard/Download/bixi-stage0/private-backups"
EXPECTED_BOOT_A_SZ=100663296
EXPECTED_INIT_BOOT_A_SZ=8388608

die() { echo "ERROR: $*" >&2; exit 1; }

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
    die "bootloader state prop is '$BL_STATE', expected 'unlocked' (SukiSU/hide plugins may spoof it; pass --allow-spoofed-locked only if BL is genuinely unlocked)."
  fi
fi

BY_NAME=""
for d in /dev/block/bootdevice/by-name /dev/block/by-name; do
  [ -d "$d" ] && { BY_NAME="$d"; break; }
done
[ -n "$BY_NAME" ] || die "cannot find by-name partition directory"

BOOT_A="$BY_NAME/boot_a"
INIT_BOOT_A="$BY_NAME/init_boot_a"
[ -e "$BOOT_A" ] || die "missing $BOOT_A"
[ -e "$INIT_BOOT_A" ] || die "missing $INIT_BOOT_A"

for f in Image init_boot-bixi-rescue.img patch-boot-gki SHA256SUMS; do
  [ -f "$PACK_DIR/$f" ] || die "missing $PACK_DIR/$f"
done

echo "=== 1. Verifying downloaded open-source pack checksums ==="
(cd "$PACK_DIR" && sha256sum -c SHA256SUMS)

echo "=== 2. Checking local stock backups ==="
[ -s "$BACKUP_DIR/boot_a.img" ] || die "missing $BACKUP_DIR/boot_a.img"
[ -s "$BACKUP_DIR/init_boot_a.img" ] || die "missing $BACKUP_DIR/init_boot_a.img"
if [ -f "/sdcard/Download/bixi-stage0/extra-backups/recovery_b.img" ]; then
  echo "OK: recovery_b.img backup present"
else
  echo "WARN: extra-backups/recovery_b.img not found (run pretest_check.sh first)"
fi

BOOT_A_SZ="$(wc -c < "$BACKUP_DIR/boot_a.img")"
INIT_BOOT_SZ="$(wc -c < "$PACK_DIR/init_boot-bixi-rescue.img")"
[ "$BOOT_A_SZ" = "$EXPECTED_BOOT_A_SZ" ] || die "boot_a backup size $BOOT_A_SZ != $EXPECTED_BOOT_A_SZ"
[ "$INIT_BOOT_SZ" = "$EXPECTED_INIT_BOOT_A_SZ" ] || die "init_boot image size $INIT_BOOT_SZ != $EXPECTED_INIT_BOOT_A_SZ"

WORK="/data/local/tmp/bixi-smoke-work"
rm -rf "$WORK"
mkdir -p "$WORK"
cp "$PACK_DIR/patch-boot-gki" "$WORK/patch-boot-gki"
chmod 755 "$WORK/patch-boot-gki"

echo "=== 3. Assembling boot-bixi-smoke.img locally (template: stock boot_a.img) ==="
"$WORK/patch-boot-gki" "$BACKUP_DIR/boot_a.img" "$PACK_DIR/Image" "$WORK/boot-bixi-smoke.img"
OUT_BOOT_SZ="$(wc -c < "$WORK/boot-bixi-smoke.img")"
[ "$OUT_BOOT_SZ" = "$EXPECTED_BOOT_A_SZ" ] || die "output boot size $OUT_BOOT_SZ != $EXPECTED_BOOT_A_SZ"

EXPECT_BOOT_SHA="$(sha256sum "$WORK/boot-bixi-smoke.img" | awk '{print $1}')"
EXPECT_INIT_SHA="$(sha256sum "$PACK_DIR/init_boot-bixi-rescue.img" | awk '{print $1}')"
echo "boot-bixi-smoke.img   sha256=$EXPECT_BOOT_SHA"
echo "init_boot-bixi-rescue sha256=$EXPECT_INIT_SHA"

if [ "$MODE" != "flash" ]; then
  echo ""
  echo "=== DRY-RUN OK (nothing flashed) ==="
  echo "To actually flash ONLY boot_a and init_boot_a, re-run with:"
  echo "  su -c sh $0 $PACK_DIR --yes-flash-slot-a --allow-spoofed-locked"
  exit 0
fi

echo "=== 4. Flashing ONLY boot_a and init_boot_a (Slot _b untouched) ==="
dd if="$WORK/boot-bixi-smoke.img" of="$BOOT_A" bs=1048576
dd if="$PACK_DIR/init_boot-bixi-rescue.img" of="$INIT_BOOT_A" bs=1048576
sync

echo "=== 5. Readback SHA-256 verification ==="
ACTUAL_BOOT_SHA="$(dd if="$BOOT_A" bs=1048576 count=96 2>/dev/null | sha256sum | awk '{print $1}')"
ACTUAL_INIT_SHA="$(dd if="$INIT_BOOT_A" bs=1048576 count=8 2>/dev/null | sha256sum | awk '{print $1}')"
echo "boot_a readback      sha256=$ACTUAL_BOOT_SHA"
echo "init_boot_a readback sha256=$ACTUAL_INIT_SHA"
[ "$ACTUAL_BOOT_SHA" = "$EXPECT_BOOT_SHA" ] || die "boot_a readback mismatch!"
[ "$ACTUAL_INIT_SHA" = "$EXPECT_INIT_SHA" ] || die "init_boot_a readback mismatch!"

echo ""
echo "=== SUCCESS: Slot A smoke images flashed & verified ==="
echo "Slot _b is UNTOUCHED. Next step: reboot to TWRP (Vol Up + Power),"
echo "switch Active Slot to A, and Reboot -> System."
echo "To return to HyperOS anytime: hold Vol Up + Power -> TWRP -> Slot B -> Reboot."