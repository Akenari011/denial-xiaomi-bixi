#!/system/bin/sh
# Install fcitx5 + Chinese Pinyin addon from Slot B root via TUNA mirror
# and preconfigure keyboard-us + pinyin for the user account in /home/*.
# Uses a temporary pacman.conf (does NOT modify /etc/pacman.conf).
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

mkdir -p "$ROOT/dev/pts" "$ROOT/proc" "$ROOT/sys"
mount --bind /dev "$ROOT/dev"
mount --bind /dev/pts "$ROOT/dev/pts" 2>/dev/null || true
mount --bind /proc "$ROOT/proc"
mount --bind /sys "$ROOT/sys"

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

echo "=== Installing fcitx5 + fcitx5-chinese-addons ==="
chroot "$ROOT" /usr/bin/pacman -S --needed --config /tmp/bixi-pacman.conf --disable-sandbox --noconfirm fcitx5 fcitx5-chinese-addons
rm -f "$PC_TMP"

# Preconfigure fcitx5 profile with keyboard-us + pinyin for every user in /home/*
for H in "$ROOT"/home/*; do
  [ -d "$H" ] || continue
  U=$(basename "$H")
  [ "$U" = "lost+found" ] && continue
  CFG="$H/.config/fcitx5"
  mkdir -p "$CFG"
  if [ ! -f "$CFG/profile" ] || ! grep -q "Name=pinyin" "$CFG/profile" 2>/dev/null; then
    cat > "$CFG/profile" <<'EOF'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=pinyin

[Groups/0/Items/0]
Name=keyboard-us
Layout=

[Groups/0/Items/1]
Name=pinyin
Layout=

[GroupOrder]
0=Default
EOF
    echo "WROTE_PROFILE=$U"
  else
    echo "PROFILE_ALREADY_HAS_PINYIN=$U"
  fi
  chroot "$ROOT" chown -R "$U:$U" "/home/$U/.config/fcitx5" 2>/dev/null || true
done

sync
cleanup
echo "FCITX5_PINYIN_OK"
