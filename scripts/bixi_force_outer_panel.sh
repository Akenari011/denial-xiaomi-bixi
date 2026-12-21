#!/system/bin/sh
set -eu

[ "$(id -u)" = "0" ] || { echo "NOT_ROOT"; exit 1; }

ROOT=/data/local/tmp/d
trap 'umount "$ROOT" 2>/dev/null || true' EXIT
umount "$ROOT" 2>/dev/null || true
mkdir -p "$ROOT"
mount -t ext4 -o rw /dev/block/by-name/denial "$ROOT" || { echo "MOUNT_FAILED"; exit 1; }
D="$ROOT/home/a/.local/state/denial"
mkdir -p "$D"
F="$D/outputs.conf"
if [ -f "$F" ] && [ ! -f "$F.bak-inner" ]; then cp -a "$F" "$F.bak-inner"; fi
cat > "$F" <<'EOF'
# Output settings managed by Denial output control.
primary=DSI-2
DSI-2=0,0
mode=DSI-2,1208,1392,120000
scale=DSI-2,2
disabled=DSI-1
EOF
sync
umount "$ROOT"
echo "FORCE_OUTER_PANEL_OK"
