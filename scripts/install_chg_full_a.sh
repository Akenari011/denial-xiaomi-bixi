#!/bin/sh
# install_chg_full_a.sh - install/uninstall full K94 charging stack on Denial A slot:
#   1. xiaomi_mca_chg.ko (main buck + instant uevent + 2s 9V PPS)
#   2. sc7601_loadsw_rs.ko (pure-Rust secondary cell 2950mA load switch)
#   3. sc8541_charger_rs.ko (pure-Rust dual 2:1 50W PPS charge pump, default on)
# Never touches any Android partition.
set -eu
umask 022
LC_ALL=C
export LC_ALL

BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download
CHG_URL=$BASE/bixi-chg-114/xiaomi_mca_chg.ko
CHG_SHA=63ade3b0866fab53e9ddbcd92d159a1c1323f8cf886e290d4abb36e59ac9d249
CP_URL=$BASE/bixi-rustcp-114/sc8541_charger_rs.ko
CP_SHA=b1ba80c657852894b7e271a8d976db682bcc60dc09a058f4195f59ca18564091
SC_URL=$BASE/bixi-sc7601-114/sc7601_loadsw_rs.ko
SC_SHA=cc8cdecf2b17cd782a6d9edd10fb738206f20a29910c74690f6edcf8686b5d8a

BIXI_DIR=/usr/lib/bixi
LOADER=/usr/lib/bixi/load-bixi-chg.sh
UNIT=/etc/systemd/system/bixi-xiaomi-chg.service

fail() { echo "ABORT: $*" >&2; exit 1; }
[ "$(id -u)" -eq 0 ] || fail NOT_ROOT
action=${1:-install}

if [ "$action" = uninstall ]; then
  systemctl disable --now bixi-xiaomi-chg.service 2>/dev/null || true
  rm -f "$UNIT" "$LOADER" "$BIXI_DIR/sc8541_charger_rs.ko" "$BIXI_DIR/sc7601_loadsw_rs.ko" "$BIXI_DIR/xiaomi_mca_chg.ko"
  rmmod sc8541_charger_rs sc7601_loadsw_rs xiaomi_mca_chg 2>/dev/null || true
  systemctl daemon-reload
  echo UNINSTALL_OK
  exit 0
fi
[ "$action" = install ] || fail "usage: $0 install|uninstall"

WORK=$(mktemp -d /tmp/bixi-chg-full.XXXXXXXX)
trap 'rm -rf "$WORK"' EXIT

fetch_verify() {
  _url=$1; _sha=$2; _dst=$3
  curl -fsSL --retry 3 --connect-timeout 15 "$_url" -o "$_dst"
  printf '%s  %s\n' "$_sha" "$_dst" | sha256sum -c - >/dev/null || fail "SHA256 mismatch: $_dst"
}

fetch_verify "$CHG_URL" "$CHG_SHA" "$WORK/xiaomi_mca_chg.ko"
fetch_verify "$CP_URL" "$CP_SHA" "$WORK/sc8541_charger_rs.ko"
fetch_verify "$SC_URL" "$SC_SHA" "$WORK/sc7601_loadsw_rs.ko"

mkdir -p "$BIXI_DIR"
install -m 0644 "$WORK/xiaomi_mca_chg.ko" "$BIXI_DIR/xiaomi_mca_chg.ko"
install -m 0644 "$WORK/sc8541_charger_rs.ko" "$BIXI_DIR/sc8541_charger_rs.ko"
install -m 0644 "$WORK/sc7601_loadsw_rs.ko" "$BIXI_DIR/sc7601_loadsw_rs.ko"

cat > "$WORK/load-bixi-chg.sh" <<'EOS'
#!/bin/sh
set -eu
BIXI_DIR=/usr/lib/bixi
rmmod sc8541_charger_rs 2>/dev/null || true
rmmod sc7601_loadsw_rs 2>/dev/null || true
rmmod xiaomi_mca_chg 2>/dev/null || true
insmod "$BIXI_DIR/xiaomi_mca_chg.ko"
insmod "$BIXI_DIR/sc7601_loadsw_rs.ko" ibat_limit_ma=2950
for _ in 1 2 3 4 5; do
  [ -e /sys/class/power_supply/bq27z561-1/device ] && break
  sleep 1
done
if [ -e /sys/class/power_supply/bq27z561-1/device ]; then
  bus=$(basename "$(dirname "$(readlink -f /sys/class/power_supply/bq27z561-1/device)")")
  if [ -w "/sys/bus/i2c/devices/$bus/new_device" ] && [ ! -e "/sys/bus/i2c/devices/${bus#i2c-}-0053" ]; then
    echo "sc7601 0x53" > "/sys/bus/i2c/devices/$bus/new_device" 2>/dev/null || true
  fi
fi
sleep 2
insmod "$BIXI_DIR/sc8541_charger_rs.ko" enable_cp=1 enable_dual=1 target_ibus_ma=4500
EOS
install -m 0755 "$WORK/load-bixi-chg.sh" "$LOADER"

cat > "$WORK/bixi-xiaomi-chg.service" <<'EOS'
[Unit]
Description=Xiaomi MIX Flip 2 full charging stack (xiaomi_mca_chg + Rust SC7601 + Rust dual SC8541)
After=local-fs.target systemd-udev-settle.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/lib/bixi/load-bixi-chg.sh
ExecStop=/bin/sh -c 'rmmod sc8541_charger_rs 2>/dev/null || true; rmmod sc7601_loadsw_rs 2>/dev/null || true; rmmod xiaomi_mca_chg 2>/dev/null || true'

[Install]
WantedBy=multi-user.target
EOS
install -m 0644 "$WORK/bixi-xiaomi-chg.service" "$UNIT"

systemctl daemon-reload
systemctl enable --now bixi-xiaomi-chg.service
echo INSTALL_CHG_FULL_OK
