#!/system/bin/sh
# Run from Slot B root to configure Denial Linux rootfs (/dev/block/by-name/denial):
#   1. Prepend Tsinghua TUNA mirror to /etc/pacman.d/mirrorlist (with backup).
#   2. Install crisp monospace + CJK fonts (ttf-jetbrains-mono, noto-fonts-cjk) and
#      write /etc/fonts/conf.d/99-bixi-monospace.conf for clean terminal rendering.
#   3. Install ladybird if available in pacman repos; otherwise install chromium.
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }
SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null || true)
[ "$SLOT" = "_b" ] || { echo "ABORT: current slot is $SLOT (expected _b)"; exit 1; }

ROOT=/data/local/tmp/d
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
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }

# 1. Prepend TUNA mirror (idempotent, backed up once).
ML="$ROOT/etc/pacman.d/mirrorlist"
TUNA="Server = https://mirrors.tuna.tsinghua.edu.cn/archlinuxarm/\$arch/\$repo"
if [ -f "$ML" ] && [ ! -f "$ML.bak-pre-tuna" ]; then
  cp -a "$ML" "$ML.bak-pre-tuna"
fi
if ! grep -q "mirrors.tuna.tsinghua.edu.cn" "$ML" 2>/dev/null; then
  { printf "%s\n" "$TUNA"; cat "$ML"; } > "$ML.new"
  mv "$ML.new" "$ML"
  echo "TUNA_MIRROR_ADDED"
else
  echo "TUNA_MIRROR_ALREADY_SET"
fi

# 2. Write monospace + CJK fontconfig rule.
mkdir -p "$ROOT/etc/fonts/conf.d"
cat > "$ROOT/etc/fonts/conf.d/99-bixi-monospace.conf" <<'EOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <alias>
    <family>monospace</family>
    <prefer>
      <family>JetBrains Mono</family>
      <family>DejaVu Sans Mono</family>
      <family>Noto Sans Mono CJK SC</family>
    </prefer>
  </alias>
  <alias>
    <family>ui-monospace</family>
    <prefer>
      <family>JetBrains Mono</family>
      <family>DejaVu Sans Mono</family>
      <family>Noto Sans Mono CJK SC</family>
    </prefer>
  </alias>
</fontconfig>
EOF
echo "FONTCONFIG_WRITTEN"

# 3. Prepare chroot networking/mounts for pacman.
mkdir -p "$ROOT/dev/pts" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev"
mount --bind /dev/pts "$ROOT/dev/pts" 2>/dev/null || true
mount --bind /proc "$ROOT/proc"
mount --bind /sys "$ROOT/sys"

# Temporary resolv.conf for chroot pacman (handles systemd-resolved symlink without altering it).
RES_TMP=/data/local/tmp/bixi_resolv.conf
printf "nameserver 223.5.5.5\nnameserver 119.29.29.29\n" > "$RES_TMP"
if [ -L "$ROOT/etc/resolv.conf" ]; then
  TARGET=$(readlink "$ROOT/etc/resolv.conf")
  case "$TARGET" in
    /*) DST="$ROOT$TARGET" ;;
    *)  DST="$ROOT/etc/$TARGET" ;;
  esac
  mkdir -p "$(dirname "$DST")"
  touch "$DST"
  mount --bind "$RES_TMP" "$DST"
elif [ -e "$ROOT/etc/resolv.conf" ]; then
  mount --bind "$RES_TMP" "$ROOT/etc/resolv.conf"
else
  cp "$RES_TMP" "$ROOT/etc/resolv.conf"
fi

# Minimal temp pacman.conf with only standard Arch Linux ARM repos (no Include = denial*).
# Original /etc/pacman.conf is NOT modified.
PC_TMP="$ROOT/tmp/bixi-pacman.conf"
cat > "$PC_TMP" <<'PCEOF'
[options]
Architecture = aarch64
# Slot B Android chroot lacks a working GPGME engine; rely on HTTPS to TUNA
# for this temporary config only (/etc/pacman.conf is untouched).
SigLevel = Never
LocalFileSigLevel = Never
[core]
Include = /etc/pacman.d/mirrorlist
[extra]
Include = /etc/pacman.d/mirrorlist
[alarm]
Include = /etc/pacman.d/mirrorlist
PCEOF
PAC_ARGS="--config /tmp/bixi-pacman.conf --disable-sandbox --noconfirm"

echo "=== Installing monospace + CJK fonts (TUNA 4 MB/s) ==="
chroot "$ROOT" /usr/bin/pacman -S --needed $PAC_ARGS ttf-jetbrains-mono noto-fonts-cjk fontconfig
chroot "$ROOT" /usr/bin/fc-cache -f || true

echo "=== Checking ladybird availability ==="
if chroot "$ROOT" /usr/bin/pacman -Si --config /tmp/bixi-pacman.conf ladybird >/dev/null 2>&1; then
  echo "INSTALLING ladybird"
  chroot "$ROOT" /usr/bin/pacman -S --needed $PAC_ARGS ladybird
else
  echo "LADYBIRD_NOT_IN_ARCHLINUXARM_REPOS -> installing chromium instead"
  chroot "$ROOT" /usr/bin/pacman -S --needed $PAC_ARGS chromium
fi
rm -f "$PC_TMP"

echo "=== fc-match monospace ==="
chroot "$ROOT" /usr/bin/fc-match monospace || true

sync
cleanup
echo "LINUX_ENV_OK"
