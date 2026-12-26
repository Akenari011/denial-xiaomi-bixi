#!/bin/sh
# install_mihomo_a.sh - install/uninstall mihomo + Zashboard UI on Denial A slot (Arch Linux ARM root).
# Usage: install_mihomo_a.sh install [config.yaml]|uninstall
# install: download and sha256-verify mihomo + UI, atomically install
#   /usr/local/bin/mihomo (755), atomically rotate /etc/mihomo/ui, install
#   /etc/mihomo/config.yaml (600; custom config or built-in default), write
#   /etc/systemd/system/mihomo.service (644), then daemon-reload and enable --now.
# uninstall: stop/disable mihomo.service, remove the service, binary and UI,
#   keep /etc/mihomo/config.yaml, then daemon-reload.
# Private mktemp dir under /tmp; cleanup only removes that private directory and
# its own staging paths, never a system directory.
set -eu
umask 077
LC_ALL=C
export LC_ALL

MIHOMO_URL=https://github.com/MetaCubeX/mihomo/releases/download/v1.19.35/mihomo-linux-arm64-v1.19.35.gz
MIHOMO_GZ_SHA=c905e5b269be631c0b0335ea23e26693d168f01ffc6bedcd818f6e7fa86fcf94
MIHOMO_BIN_SHA=482a2c247334e892356598d956d492067d100cc7cc874145b0e0c96e4529db13
UI_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-proxy-mihomo/zashboard-ui.tar.gz
UI_TGZ_SHA=ab023d9aaa3f8c896991a4ad4177ccc6b16adeae5a0f76fb00ef7cc357d8238d

BIN_DIR=/usr/local/bin
BIN=/usr/local/bin/mihomo
MIHOMO_DIR=/etc/mihomo
UI_DIR=/etc/mihomo/ui
CONFIG=/etc/mihomo/config.yaml
UNIT_DIR=/etc/systemd/system
UNIT=/etc/systemd/system/mihomo.service

WORK=
STAGE_BIN=
STAGE_CFG=
STAGE_UI=
STAGE_UNIT=
OLD_UI=
CONFIG_SRC=

usage() { echo "usage: install_mihomo_a.sh install [config.yaml]|uninstall" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "MISSING_COMMAND $1"
}

remove_tree() {
  _rt=$1
  [ -n "$_rt" ] || return 1
  if [ ! -e "$_rt" ] && [ ! -L "$_rt" ]; then return 0; fi
  case "$_rt" in
    /tmp/mihomo-inst.*|"$MIHOMO_DIR"/.ui.new.*|"$MIHOMO_DIR"/.ui.old.*) ;;
    *) return 1 ;;
  esac
  if [ -L "$_rt" ]; then rm -f -- "$_rt" || return 1; return 0; fi
  [ -d "$_rt" ] || return 1
  find "$_rt" -mindepth 1 -depth -delete 2>/dev/null || return 1
  rmdir "$_rt" 2>/dev/null || return 1
  return 0
}

cleanup() {
  _st=$?
  set +e
  if [ -n "$STAGE_BIN" ]; then rm -f -- "$STAGE_BIN" 2>/dev/null; fi
  if [ -n "$STAGE_CFG" ]; then rm -f -- "$STAGE_CFG" 2>/dev/null; fi
  if [ -n "$STAGE_UNIT" ]; then rm -f -- "$STAGE_UNIT" 2>/dev/null; fi
  if [ -n "$STAGE_UI" ]; then remove_tree "$STAGE_UI" 2>/dev/null; fi
  if [ -n "$OLD_UI" ]; then
    if [ -e "$OLD_UI" ] || [ -L "$OLD_UI" ]; then
      if [ ! -e "$UI_DIR" ] && [ ! -L "$UI_DIR" ]; then
        mv "$OLD_UI" "$UI_DIR" 2>/dev/null || true
      else
        remove_tree "$OLD_UI" 2>/dev/null || true
      fi
    fi
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then remove_tree "$WORK" 2>/dev/null; fi
  exit $_st
}

ensure_dir() {
  _ed=$1
  [ -n "$_ed" ] || fail "PATH_ESCAPE $1"
  case "$_ed" in
    /*) _erest=${_ed#/}; _ecur= ;;
    *) fail "PATH_ESCAPE $_ed" ;;
  esac
  while [ -n "$_erest" ]; do
    _ecomp=${_erest%%/*}
    if [ "$_erest" = "$_ecomp" ]; then _erest=; else _erest=${_erest#*/}; fi
    [ -n "$_ecomp" ] || continue
    _ecur="$_ecur/$_ecomp"
    if [ -L "$_ecur" ]; then fail "SYMLINK $_ecur"; fi
    if [ -d "$_ecur" ]; then continue; fi
    if [ -e "$_ecur" ]; then fail "NOT_DIR $_ecur"; fi
    mkdir "$_ecur" || fail "MKDIR_FAILED $_ecur"
    chmod 755 "$_ecur" || fail "CHMOD_FAILED $_ecur"
  done
}

write_default_config() {
  cat > "$1" <<'YAML'
mixed-port: 7890
allow-lan: false
mode: rule
log-level: info
external-controller: 127.0.0.1:9090
external-ui: /etc/mihomo/ui
dns: { enable: true, enhanced-mode: fake-ip, nameserver: [223.5.5.5, 119.29.29.29] }
tun: { enable: true, stack: mixed, auto-route: true, auto-detect-interface: true, dns-hijack: ['any:53'] }
YAML
}

write_unit() {
  cat > "$1" <<'UNIT'
[Unit]
Description=mihomo (Clash.Meta) proxy daemon
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/mihomo -d /etc/mihomo -ext-ui /etc/mihomo/ui -ext-ctl 127.0.0.1:9090
Restart=on-failure
RestartSec=5
LimitNOFILE=65535
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT
}

check_config_arg() {
  if [ -n "$CONFIG_SRC" ]; then
    if [ -L "$CONFIG_SRC" ]; then fail "SYMLINK $CONFIG_SRC"; fi
    if [ ! -f "$CONFIG_SRC" ] || [ ! -r "$CONFIG_SRC" ]; then fail "CONFIG_NOT_READABLE $CONFIG_SRC"; fi
  fi
}

preflight_targets() {
  if [ -L "$BIN" ]; then fail "SYMLINK $BIN"; fi
  if [ -e "$BIN" ] && [ ! -f "$BIN" ]; then fail "NOT_REGULAR $BIN"; fi
  if [ -L "$UNIT" ]; then fail "SYMLINK $UNIT"; fi
  if [ -e "$UNIT" ] && [ ! -f "$UNIT" ]; then fail "NOT_REGULAR $UNIT"; fi
  if [ -L "$UI_DIR" ]; then fail "SYMLINK $UI_DIR"; fi
  if [ -e "$UI_DIR" ] && [ ! -d "$UI_DIR" ]; then fail "NOT_DIR $UI_DIR"; fi
  if [ -L "$CONFIG" ]; then fail "SYMLINK $CONFIG"; fi
  if [ -e "$CONFIG" ] && [ ! -f "$CONFIG" ]; then fail "NOT_REGULAR $CONFIG"; fi
  if [ -n "$CONFIG_SRC" ]; then
    if [ -L "$CONFIG_SRC" ]; then fail "SYMLINK $CONFIG_SRC"; fi
    if [ ! -f "$CONFIG_SRC" ] || [ ! -r "$CONFIG_SRC" ]; then fail "CONFIG_NOT_READABLE $CONFIG_SRC"; fi
  fi
}

install_binary() {
  STAGE_BIN=$(mktemp "$BIN_DIR/.mihomo.XXXXXXXX") || fail STAGE_FAILED
  cp "$WORK/mihomo.bin" "$STAGE_BIN" || fail STAGE_FAILED
  chmod 755 "$STAGE_BIN" || fail CHMOD_FAILED
  echo "$MIHOMO_BIN_SHA  $STAGE_BIN" | sha256sum -c - >/dev/null || fail BIN_SHA_MISMATCH
  mv -f "$STAGE_BIN" "$BIN" || fail RENAME_FAILED
  STAGE_BIN=
  echo "$MIHOMO_BIN_SHA  $BIN" | sha256sum -c - >/dev/null || fail BIN_VERIFY_FAILED
  echo "BIN=$BIN"
}

install_ui() {
  STAGE_UI=$(mktemp -d "$MIHOMO_DIR/.ui.new.XXXXXXXX") || fail STAGE_FAILED
  cp -a "$WORK/ui.extract/." "$STAGE_UI/" || fail UI_STAGE_FAILED
  chmod 755 "$STAGE_UI" || fail CHMOD_FAILED
  [ -n "$(ls -A "$STAGE_UI" 2>/dev/null)" ] || fail UI_STAGE_EMPTY
  if [ -e "$UI_DIR" ]; then
    OLD_UI="$MIHOMO_DIR/.ui.old.$$"
    if [ -e "$OLD_UI" ] || [ -L "$OLD_UI" ]; then fail "OLD_UI_EXISTS $OLD_UI"; fi
    mv "$UI_DIR" "$OLD_UI" || fail UI_ROTATE_FAILED
  fi
  if mv "$STAGE_UI" "$UI_DIR"; then
    STAGE_UI=
  else
    fail UI_RENAME_FAILED
  fi
  if [ -n "$OLD_UI" ] && [ -e "$OLD_UI" ]; then
    remove_tree "$OLD_UI" || fail "UI_OLD_REMOVE_FAILED $OLD_UI"
    OLD_UI=
  fi
  echo "UI_DIR=$UI_DIR"
}

install_config() {
  if [ -n "$CONFIG_SRC" ]; then
    STAGE_CFG=$(mktemp "$MIHOMO_DIR/.config.yaml.XXXXXXXX") || fail STAGE_FAILED
    cp "$CONFIG_SRC" "$STAGE_CFG" || fail CONFIG_COPY_FAILED
    chmod 600 "$STAGE_CFG" || fail CHMOD_FAILED
    cmp -s "$CONFIG_SRC" "$STAGE_CFG" || fail CONFIG_VERIFY_FAILED
    mv -f "$STAGE_CFG" "$CONFIG" || fail RENAME_FAILED
    STAGE_CFG=
    cmp -s "$CONFIG_SRC" "$CONFIG" || fail CONFIG_VERIFY_FAILED
    echo "CONFIG=$CONFIG"
  elif [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
    if [ -L "$CONFIG" ] || [ ! -f "$CONFIG" ]; then fail "CONFIG_NOT_REGULAR $CONFIG"; fi
    echo "KEEP_CONFIG $CONFIG (preserved)"
  else
    STAGE_CFG=$(mktemp "$MIHOMO_DIR/.config.yaml.XXXXXXXX") || fail STAGE_FAILED
    write_default_config "$STAGE_CFG" || fail WRITE_FAILED
    chmod 600 "$STAGE_CFG" || fail CHMOD_FAILED
    mv -f "$STAGE_CFG" "$CONFIG" || fail RENAME_FAILED
    STAGE_CFG=
    [ -f "$CONFIG" ] || fail CONFIG_VERIFY_FAILED
    echo "DEFAULT_CONFIG=$CONFIG"
  fi
}

install_unit() {
  STAGE_UNIT=$(mktemp "$UNIT_DIR/.mihomo.service.XXXXXXXX") || fail STAGE_FAILED
  write_unit "$STAGE_UNIT" || fail WRITE_FAILED
  chmod 644 "$STAGE_UNIT" || fail CHMOD_FAILED
  write_unit "$WORK/expected.unit" || fail WRITE_FAILED
  cmp -s "$STAGE_UNIT" "$WORK/expected.unit" || fail UNIT_VERIFY_FAILED
  mv -f "$STAGE_UNIT" "$UNIT" || fail RENAME_FAILED
  STAGE_UNIT=
  cmp -s "$UNIT" "$WORK/expected.unit" || fail UNIT_VERIFY_FAILED
  echo "UNIT=$UNIT"
}

do_install() {
  if [ "$#" -gt 1 ]; then usage; fi
  if [ "$#" -eq 1 ]; then CONFIG_SRC=$1; fi
  check_config_arg

  curl -fL "$MIHOMO_URL" -o "$WORK/mihomo.gz" || fail MIHOMO_DOWNLOAD_FAILED
  echo "$MIHOMO_GZ_SHA  $WORK/mihomo.gz" | sha256sum -c - >/dev/null || fail MIHOMO_GZ_SHA_MISMATCH
  gzip -dc "$WORK/mihomo.gz" > "$WORK/mihomo.bin" || fail GZIP_FAILED
  echo "$MIHOMO_BIN_SHA  $WORK/mihomo.bin" | sha256sum -c - >/dev/null || fail MIHOMO_BIN_SHA_MISMATCH

  curl -fL "$UI_URL" -o "$WORK/ui.tar.gz" || fail UI_DOWNLOAD_FAILED
  echo "$UI_TGZ_SHA  $WORK/ui.tar.gz" | sha256sum -c - >/dev/null || fail UI_TGZ_SHA_MISMATCH
  mkdir "$WORK/ui.extract" || fail MKDIR_FAILED
  ( umask 022; tar -xzf "$WORK/ui.tar.gz" -C "$WORK/ui.extract" ) || fail UI_EXTRACT_FAILED
  [ -n "$(ls -A "$WORK/ui.extract" 2>/dev/null)" ] || fail UI_EMPTY

  preflight_targets
  ensure_dir "$BIN_DIR"
  ensure_dir "$MIHOMO_DIR"
  ensure_dir "$UNIT_DIR"

  install_binary
  install_ui
  install_config
  install_unit

  systemctl daemon-reload || fail SYSTEMCTL_DAEMON_RELOAD_FAILED
  systemctl enable --now mihomo.service || fail SYSTEMCTL_ENABLE_FAILED
  echo "MIHOMO_INSTALL_OK"
  echo "UI=http://127.0.0.1:9090/ui"
}

remove_file() {
  _rf=$1
  if [ -L "$_rf" ]; then
    rm -f -- "$_rf" || fail "RM_FAILED $_rf"
    echo "REMOVED $_rf"
  elif [ -e "$_rf" ]; then
    [ -f "$_rf" ] || fail "NOT_REGULAR $_rf"
    rm -f -- "$_rf" || fail "RM_FAILED $_rf"
    echo "REMOVED $_rf"
  else
    echo "ABSENT $_rf"
  fi
}

do_uninstall() {
  systemctl stop mihomo.service 2>/dev/null || true
  systemctl disable mihomo.service 2>/dev/null || true

  remove_file "$UNIT"
  remove_file "$BIN"
  if [ -L "$UI_DIR" ]; then
    rm -f -- "$UI_DIR" || fail "RM_FAILED $UI_DIR"
    echo "REMOVED $UI_DIR"
  elif [ -e "$UI_DIR" ]; then
    [ -d "$UI_DIR" ] || fail "NOT_DIR $UI_DIR"
    OLD_UI="$MIHOMO_DIR/.ui.old.$$"
    if [ -e "$OLD_UI" ] || [ -L "$OLD_UI" ]; then fail "OLD_UI_EXISTS $OLD_UI"; fi
    mv "$UI_DIR" "$OLD_UI" || fail UI_ROTATE_FAILED
    remove_tree "$OLD_UI" || fail "UI_REMOVE_FAILED $OLD_UI"
    OLD_UI=
    echo "REMOVED $UI_DIR"
  else
    echo "ABSENT $UI_DIR"
  fi
  if [ -e "$CONFIG" ] || [ -L "$CONFIG" ]; then
    echo "KEEP_CONFIG $CONFIG (preserved)"
  else
    echo "ABSENT $CONFIG"
  fi
  systemctl daemon-reload || fail SYSTEMCTL_DAEMON_RELOAD_FAILED
  echo "MIHOMO_UNINSTALL_OK"
}

main() {
  [ "$#" -ge 1 ] || usage
  ACTION=$1
  shift
  case "$ACTION" in
    install) [ "$#" -le 1 ] || usage ;;
    uninstall) [ "$#" -eq 0 ] || usage ;;
    *) usage ;;
  esac

  [ "$(id -u)" = 0 ] || fail NOT_ROOT
  need_cmd systemctl
  need_cmd curl
  need_cmd gzip
  need_cmd tar
  need_cmd sha256sum

  WORK=$(mktemp -d /tmp/mihomo-inst.XXXXXXXX) || fail NO_TMP
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  if [ "$ACTION" = install ]; then do_install "$@"; else do_uninstall; fi
}

main "$@"
