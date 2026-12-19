#!/system/bin/sh
# Pure read-only pre-test check (+ optional missing recovery/metadata/GPT backup)
# for Xiaomi MIX Flip 2 (bixi, SM8750) before Slot A smoke testing.
# Safe to run on stock HyperOS with SukiSU root: NEVER writes to any block device.
set -u

OUT_DIR="${1:-/sdcard/Download/bixi-stage0}"
EXTRA_BK="$OUT_DIR/extra-backups"
REPORT="$OUT_DIR/pretest_report.txt"
mkdir -p "$OUT_DIR" "$EXTRA_BK"

BY_NAME=""
for d in /dev/block/bootdevice/by-name /dev/block/by-name; do
  if [ -d "$d" ]; then
    BY_NAME="$d"
    break
  fi
done

backup_if_missing() {
  part="$1"
  dst="$EXTRA_BK/${part}.img"
  src="$BY_NAME/$part"
  if [ -z "$BY_NAME" ] || [ ! -e "$src" ]; then
    echo "SKIP $part (missing)"
    return
  fi
  if [ -s "$dst" ]; then
    echo "EXISTS $part -> $dst ($(wc -c < "$dst") bytes)"
    return
  fi
  if dd if="$src" of="$dst" bs=1048576 2>/dev/null; then
    chmod 644 "$dst" 2>/dev/null || true
    echo "BACKED_UP $part -> $dst ($(wc -c < "$dst") bytes) sha256=$(sha256sum "$dst" | awk '{print $1}')"
  else
    echo "WARN failed to backup $part"
  fi
}

{
  echo "=== bixi pre-test check ==="
  date -u 2>/dev/null || date
  echo "slot_suffix=$(getprop ro.boot.slot_suffix 2>/dev/null)"
  echo "bootloader_state=$(getprop ro.boot.vbmeta.device_state 2>/dev/null)"
  echo "by_name=$BY_NAME"

  echo ""
  echo "=== Available CLI tools ==="
  for t in dd sha256sum curl wget python3 lz4 gzip xz cpio sgdisk parted gdisk mkfs.ext4 mkfs.f2fs resize.f2fs mkfs.erofs busybox toybox tar chmod; do
    p="$(command -v "$t" 2>/dev/null || true)"
    if [ -n "$p" ]; then
      echo "OK   $t -> $p"
    else
      echo "MISS $t"
    fi
  done

  echo ""
  echo "=== Existing backups in $OUT_DIR ==="
  ls -lh "$OUT_DIR" 2>&1 || true
  if [ -d "$OUT_DIR/private-backups" ]; then
    echo "--- private-backups ---"
    ls -lh "$OUT_DIR/private-backups" 2>&1 || true
    for f in boot_a.img boot_b.img init_boot_a.img init_boot_b.img; do
      if [ -f "$OUT_DIR/private-backups/$f" ]; then
        echo "sha256 $f: $(sha256sum "$OUT_DIR/private-backups/$f" | awk '{print $1}')"
      else
        echo "MISSING private-backups/$f"
      fi
    done
  fi

  echo ""
  echo "=== Extra backups (read-only dd to sdcard) ==="
  backup_if_missing recovery_a
  backup_if_missing recovery_b
  backup_if_missing metadata
  if [ -b /dev/block/sda ]; then
    if command -v sgdisk >/dev/null 2>&1 && [ ! -s "$EXTRA_BK/gpt_sda.sgdisk" ]; then
      sgdisk --backup="$EXTRA_BK/gpt_sda.sgdisk" /dev/block/sda 2>&1 || true
    fi
    if [ ! -s "$EXTRA_BK/sda_gpt_first1m.bin" ]; then
      dd if=/dev/block/sda of="$EXTRA_BK/sda_gpt_first1m.bin" bs=4096 count=256 2>/dev/null || true
    fi
    echo "sda first1m sha256: $(sha256sum "$EXTRA_BK/sda_gpt_first1m.bin" 2>/dev/null | awk '{print $1}')"
  fi

  echo ""
  echo "=== boot_a / boot_b / init_boot_a header & AVB summary (read-only) ==="
  for p in boot_a boot_b init_boot_a; do
    dev="$BY_NAME/$p"
    [ -e "$dev" ] || { echo "$p: missing"; continue; }
    sz="$(blockdev --getsize64 "$dev" 2>/dev/null || wc -c < "$dev")"
    echo "--- $p ($dev, $sz bytes) ---"
    echo "header magic+sizes (off 0, 48B hex):"
    dd if="$dev" bs=1 skip=0 count=48 2>/dev/null | od -An -tx1
    echo "os_version (off 44, 4B) & sig_size (off 1580, 4B):"
    dd if="$dev" bs=1 skip=1580 count=8 2>/dev/null | od -An -tx1
    echo "payload first 16B (off 4096):"
    dd if="$dev" bs=1 skip=4096 count=16 2>/dev/null | od -An -tx1
    echo "AVB footer last 64B:"
    f_off=$((sz - 64))
    dd if="$dev" bs=1 skip="$f_off" count=64 2>/dev/null | od -An -tx1
  done

  echo ""
  echo "=== /data space & sda partition table ==="
  df -h /data /sdcard 2>&1 || true
  if command -v sgdisk >/dev/null 2>&1; then
    sgdisk -p /dev/block/sda 2>&1 | tail -n 30 || true
  elif command -v parted >/dev/null 2>&1; then
    parted -s /dev/block/sda unit s print 2>&1 | tail -n 30 || true
  else
    cat /proc/partitions 2>&1 | grep -E 'sda|sde' || true
  fi

  echo ""
  echo "=== pstore check ==="
  ls -la /sys/fs/pstore 2>&1 || true

  echo ""
  echo "=== DONE ==="
} > "$REPORT"

chmod 644 "$REPORT" 2>/dev/null || true
echo "Saved report: $REPORT"
echo "Report size: $(wc -c < "$REPORT") bytes"