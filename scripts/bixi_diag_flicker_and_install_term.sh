#!/system/bin/sh
# Run from Slot B root:
#   1. Capture latest boot panel/bl/dsi/dpu/dmail logs -> /sdcard/Download/bixi_flicker_diag.txt
#   2. Install touch-friendly Wayland terminal (gnome-console/kgx + wl-clipboard) via TUNA mirror
#      using temp /tmp/bixi-pacman.conf (no gpgme in Android chroot; /etc/pacman.conf untouched).
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
OUT=/sdcard/Download/bixi_flicker_diag.txt
cleanup() {
  umount "$ROOT/run/systemd/resolve/stub-resolv.conf" 2>/dev/null || true
  umount "$ROOT/etc/resolv.conf" 2>/dev/null || true
  umount "$ROOT/sys" 2>/dev/null || true
  umount "$ROOT/proc" 2>/dev/null || true
  umount "$ROOT/dev/pts" 2>/dev/null || true
  umount "$ROOT/dev" 2>/dev/null || true
  umount "$ROOT" 2>/dev/null || true
}
trap cleanup EXIT
cleanup

mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_ROOT_FAILED"; exit 1; }
mkdir -p "$ROOT/dev" "$ROOT/dev/pts" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev" 2>/dev/null || true
mount --bind /dev/pts "$ROOT/dev/pts" 2>/dev/null || true
mount --bind /proc "$ROOT/proc" 2>/dev/null || true
mount --bind /sys "$ROOT/sys" 2>/dev/null || true

# 1. Capture flicker + modem diagnostics (read-only)
{
  echo "=== boots (last 6) ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --list-boots --no-pager 2>&1 | tail -n 6 || true
  echo "=== boot 0: panel / backlight / dsi / dpu / bixi: ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 -k --no-pager 2>&1 | grep -iE "bixi:|panel-xiaomi|bl update|bl delayed|dsi[01]|dpu|cmd dma|resetting DSI|Turning OFF PHY|PLL turned on|Smart Transmit|remoteproc0" | tail -n 120 || true
  echo "=== boot 0: deniald brightness / dmail ==="
  chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b 0 --no-pager 2>&1 | grep -iE "brightness|backlight|dmail|modem-setup|1137|0x000e" | tail -n 60 || true
} > "$OUT"
echo "DIAG_SAVED=$OUT ($(wc -c < "$OUT") bytes)"

# 2. Bind DNS into chroot for pacman
RESOLV_TMP="$ROOT/tmp/bixi-resolv.conf"
printf "nameserver 223.5.5.5\nnameserver 119.29.29.29\n" > "$RESOLV_TMP"
if [ -L "$ROOT/etc/resolv.conf" ]; then
  TARGET=$(readlink "$ROOT/etc/resolv.conf" || true)
  case "$TARGET" in
    /*) FULL="$ROOT$TARGET" ;;
    *) FULL="$ROOT/etc/$TARGET" ;;
  esac
  mkdir -p "$(dirname "$FULL")"
  touch "$FULL"
  mount --bind "$RESOLV_TMP" "$FULL" 2>/dev/null || cp -f "$RESOLV_TMP" "$FULL"
else
  touch "$ROOT/etc/resolv.conf"
  mount --bind "$RESOLV_TMP" "$ROOT/etc/resolv.conf" 2>/dev/null || true
fi

PC_TMP="$ROOT/tmp/bixi-pacman.conf"
cat > "$PC_TMP" <<'PCEOF'
[options]
Architecture = aarch64
SigLevel = Never
LocalFileSigLevel = Never
[core]
Include = /etc/pacman.d/mirrorlist
[extra]
Include = /etc/pacman.d/mirrorlist
[alarm]
Include = /etc/pacman.d/mirrorlist
PCEOF

echo "=== Installing gnome-console (kgx) + wl-clipboard ==="
chroot "$ROOT" /usr/bin/pacman --config /tmp/bixi-pacman.conf --disable-sandbox --noconfirm -Sy --needed gnome-console wl-clipboard || {
  echo "NOTE: gnome-console failed, falling back to xfce4-terminal + wl-clipboard"
  chroot "$ROOT" /usr/bin/pacman --config /tmp/bixi-pacman.conf --disable-sandbox --noconfirm -S --needed xfce4-terminal wl-clipboard
}
rm -f "$PC_TMP" "$RESOLV_TMP"
echo "TERM_AND_DIAG_OK"
