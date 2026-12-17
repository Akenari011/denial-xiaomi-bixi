#!/system/bin/sh
# Stage 0 Read-Only Hardware Survey & Boot Partition Backup for Xiaomi MIX Flip 2 (bixi)
# Safe to run directly on the rooted phone (SukiSU / Magisk) via Termux or root shell.
# NEVER writes to any block device or modifies active slot.

set -u

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: Please run as root: su -c sh $0" >&2
  exit 1
fi

OUT_BASE="/sdcard/Download/bixi-stage0"
SHARE_DIR="$OUT_BASE/share"
BACKUP_DIR="$OUT_BASE/private-backups"
SKIP_BACKUP=0

for arg in "$@"; do
  case "$arg" in
    --no-backup) SKIP_BACKUP=1 ;;
  esac
done

rm -rf "$SHARE_DIR"
mkdir -p "$SHARE_DIR/proc" "$SHARE_DIR/sys" "$SHARE_DIR/fw_lists" "$BACKUP_DIR"

echo "=== [1/6] Checking device identity & active slot ==="
SLOT_SUFFIX="$(getprop ro.boot.slot_suffix 2>/dev/null || echo unknown)"
DEVICE_NAME="$(getprop ro.product.device 2>/dev/null || echo unknown)"
PRODUCT_MODEL="$(getprop ro.product.model 2>/dev/null || echo unknown)"
SOC_MODEL="$(getprop ro.soc.model 2>/dev/null || getprop ro.hardware 2>/dev/null || echo unknown)"
OS_VERSION="$(getprop ro.build.version.release 2>/dev/null || echo unknown)"
SPL="$(getprop ro.build.version.security_patch 2>/dev/null || echo unknown)"
FINGERPRINT="$(getprop ro.build.fingerprint 2>/dev/null || echo unknown)"

cat <<EOF > "$SHARE_DIR/device_summary.txt"
timestamp_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date)
device=$DEVICE_NAME
model=$PRODUCT_MODEL
soc=$SOC_MODEL
active_slot_suffix=$SLOT_SUFFIX
android_release=$OS_VERSION
security_patch=$SPL
fingerprint=$FINGERPRINT
uname=$(uname -a)
EOF

cat "$SHARE_DIR/device_summary.txt"

echo "=== [2/6] Capturing /sys/firmware/fdt & /proc boot info ==="
if [ -r /sys/firmware/fdt ]; then
  cp /sys/firmware/fdt "$SHARE_DIR/fdt.dtb"
  sha256sum "$SHARE_DIR/fdt.dtb" > "$SHARE_DIR/fdt.dtb.sha256" 2>/dev/null || true
else
  echo "WARN: /sys/firmware/fdt not readable" >&2
fi

for f in cmdline bootconfig iomem partitions mounts version; do
  if [ -r "/proc/$f" ]; then
    cp "/proc/$f" "$SHARE_DIR/proc/$f"
  fi
done

if [ -r /proc/bus/input/devices ]; then
  cp /proc/bus/input/devices "$SHARE_DIR/proc/input_devices"
fi

echo "=== [3/6] Capturing sysfs hardware topology (DRM, touch, power, audio, sensors) ==="
{
  echo "--- /sys/class/drm ---"
  for p in /sys/class/drm/card*-*; do
    [ -e "$p" ] || continue
    echo "CONNECTOR: $p"
    echo "  status=$(cat "$p/status" 2>/dev/null || echo ?)"
    echo "  enabled=$(cat "$p/enabled" 2>/dev/null || echo ?)"
    echo "  modes:"
    sed 's/^/    /' "$p/modes" 2>/dev/null || true
  done

  echo "--- /sys/class/backlight ---"
  for p in /sys/class/backlight/*; do
    [ -e "$p" ] || continue
    echo "BACKLIGHT: $p max=$(cat "$p/max_brightness" 2>/dev/null) cur=$(cat "$p/brightness" 2>/dev/null)"
  done

  echo "--- /sys/class/power_supply ---"
  for p in /sys/class/power_supply/*; do
    [ -e "$p" ] || continue
    echo "PSY: $p type=$(cat "$p/type" 2>/dev/null) status=$(cat "$p/status" 2>/dev/null) cap=$(cat "$p/capacity" 2>/dev/null)"
  done

  echo "--- /proc/asound ---"
  cat /proc/asound/cards 2>/dev/null || true
  cat /proc/asound/pcm 2>/dev/null || true

  echo "--- Loaded modules ---"
  cat /proc/modules 2>/dev/null || lsmod 2>/dev/null || true
} > "$SHARE_DIR/sys/hw_topology.txt"

echo "=== [4/6] Capturing filtered kernel probe logs & firmware file lists ==="
dmesg 2>/dev/null | grep -iE "drm|dsi|sde|panel|synaptics|goodix|tcm|hall|lid|ufs|dwc3|qcom|wcd|cs35|tfa|aw88|ath12k|wcn|bt|ipa|rmtfs|battmgr|bq27|sc85|xiaomi|fp|spmi|tlmm|glink|adsp|cdsp|modem" > "$SHARE_DIR/dmesg-hw-filtered.txt" || true

for dir in /vendor/firmware /vendor/firmware_mnt /vendor/etc /odm/firmware /vendor/lib/modules; do
  if [ -d "$dir" ]; then
    outname="$(echo "$dir" | tr '/' '_' | sed 's/^_//').txt"
    ls -laR "$dir" > "$SHARE_DIR/fw_lists/$outname" 2>/dev/null || true
  fi
done

echo "=== [5/6] Auditing A/B boot-chain partitions (checking for blank partitions on inactive slot) ==="
BY_NAME=""
for candidate in /dev/block/bootdevice/by-name /dev/block/by-name; do
  if [ -d "$candidate" ]; then
    BY_NAME="$candidate"
    break
  fi
done

AUDIT_FILE="$SHARE_DIR/ab_partition_audit.txt"
echo "by_name_dir=$BY_NAME" > "$AUDIT_FILE"
printf "%-20s %-35s %-12s %-8s %s\n" "PARTITION" "REAL_BLOCK" "SIZE_BYTES" "ALL_ZERO" "SHA256" >> "$AUDIT_FILE"

PART_BASES="boot init_boot vendor_boot dtbo vbmeta vbmeta_system imagefv abl xbl xbl_config"

check_one_part() {
  pname="$1"
  ppath="$BY_NAME/$pname"
  if [ ! -e "$ppath" ]; then
    printf "%-20s %-35s %-12s %-8s %s\n" "$pname" "MISSING" "-" "-" "-" >> "$AUDIT_FILE"
    return 1
  fi
  realblk="$(readlink -f "$ppath" 2>/dev/null || echo "$ppath")"
  sz="$(blockdev --getsize64 "$ppath" 2>/dev/null || wc -c < "$ppath" 2>/dev/null || echo 0)"
  # Check if first 64 KiB are all zero bytes (detect blank inactive-slot partitions)
  nonzero="$(dd if="$ppath" bs=4096 count=16 2>/dev/null | tr -d '\000' | wc -c)"
  if [ "$nonzero" -eq 0 ]; then
    is_zero="YES_BLANK"
  else
    is_zero="no"
  fi
  hash="$(sha256sum "$ppath" 2>/dev/null | awk '{print $1}')"
  printf "%-20s %-35s %-12s %-8s %s\n" "$pname" "$realblk" "$sz" "$is_zero" "$hash" >> "$AUDIT_FILE"
  return 0
}

if [ -n "$BY_NAME" ]; then
  ls -la "$BY_NAME" > "$SHARE_DIR/by_name_listing.txt" 2>/dev/null || true
  for base in $PART_BASES; do
    for sfx in _a _b; do
      check_one_part "${base}${sfx}" || true
    done
  done
  check_one_part "super" || true
fi
cat "$AUDIT_FILE"

echo "=== [6/6] Backing up A/B boot-chain images locally ==="
if [ "$SKIP_BACKUP" -eq 0 ] && [ -n "$BY_NAME" ]; then
  BACKUP_TARGETS="boot_a boot_b init_boot_a init_boot_b vendor_boot_a vendor_boot_b dtbo_a dtbo_b vbmeta_a vbmeta_b vbmeta_system_a vbmeta_system_b"
  rm -f "$BACKUP_DIR/SHA256SUMS"
  for pname in $BACKUP_TARGETS; do
    ppath="$BY_NAME/$pname"
    [ -e "$ppath" ] || continue
    echo "  Backing up $pname ..."
    dd if="$ppath" of="$BACKUP_DIR/${pname}.img" bs=1048576 2>/dev/null
    sha256sum "$BACKUP_DIR/${pname}.img" >> "$BACKUP_DIR/SHA256SUMS"
  done
  echo "Private backups saved to: $BACKUP_DIR (DO NOT upload publicly!)"
else
  echo "Skipped partition backups (--no-backup or missing by-name)."
fi

tar -czf "$OUT_BASE/bixi-survey-share.tar.gz" -C "$OUT_BASE" share
echo ""
echo "DONE!"
echo "Shareable survey archive (safe to share): $OUT_BASE/bixi-survey-share.tar.gz"
echo "Private partition backups (keep local):   $BACKUP_DIR"
