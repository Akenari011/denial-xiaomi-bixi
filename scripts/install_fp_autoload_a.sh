#!/bin/sh
# install_fp_autoload_a.sh - install/uninstall Goodix QTEE fingerprint tee-fp autoload on Denial A slot (Arch Linux ARM root).
# Usage: install_fp_autoload_a.sh install|uninstall
# install: ensure /usr/lib/bixi/tee-fp.ko (download + sha256 verify, or reuse a
#   matching existing file), atomically write bixi-tee-fp.service and the
#   gf3626-qtee-resident.service drop-in, then systemctl daemon-reload and
#   enable/start. uninstall: disable --now, remove the unit, drop-in and verified
#   ko, daemon-reload. Never touches any Android partition.
# Private mktemp dir; cleanup only removes that private directory.
set -eu
umask 077
LC_ALL=C
export LC_ALL

KO_URL=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-kernel-71/tee-fp.ko
KO_SHA=b5ca60b6d491065c6fbd068583713928b02ba4e9f74c381fae9a7a5f2de8bdb3

BIXI_DIR=/usr/lib/bixi
KO=/usr/lib/bixi/tee-fp.ko
UNIT_DIR=/etc/systemd/system
UNIT=/etc/systemd/system/bixi-tee-fp.service
DROPIN_DIR=/etc/systemd/system/gf3626-qtee-resident.service.d
DROPIN=/etc/systemd/system/gf3626-qtee-resident.service.d/79-bixi-tee-fp.conf

WORK=
STAGE_KO=
STAGE_UNIT=
STAGE_DROPIN=

usage() { echo "usage: install_fp_autoload_a.sh install|uninstall" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "MISSING_COMMAND $1"
}

remove_tree() {
  _rt=$1
  [ -n "$_rt" ] || return 1
  if [ ! -e "$_rt" ] && [ ! -L "$_rt" ]; then return 0; fi
  case "$_rt" in
    /tmp/fp-autoload.*) ;;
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
  if [ -n "$STAGE_KO" ]; then rm -f -- "$STAGE_KO" 2>/dev/null; fi
  if [ -n "$STAGE_UNIT" ]; then rm -f -- "$STAGE_UNIT" 2>/dev/null; fi
  if [ -n "$STAGE_DROPIN" ]; then rm -f -- "$STAGE_DROPIN" 2>/dev/null; fi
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

check_regular() {
  [ ! -L "$1" ] || fail "SYMLINK $1"
  [ -f "$1" ] || fail "MISSING $1"
  [ "$(readlink -f "$1" 2>/dev/null || true)" = "$1" ] || fail "PATH_ESCAPE $1"
}

check_bixi_dir() {
  if [ -L "$BIXI_DIR" ]; then fail "SYMLINK $BIXI_DIR"; fi
  if [ ! -e "$BIXI_DIR" ]; then
    mkdir -p "$BIXI_DIR" || fail "MKDIR_FAILED $BIXI_DIR"
    chmod 755 "$BIXI_DIR" || fail "CHMOD_FAILED $BIXI_DIR"
  fi
  [ -d "$BIXI_DIR" ] || fail "NOT_DIR $BIXI_DIR"
  _bu=$(stat -c %u "$BIXI_DIR" 2>/dev/null || true)
  [ "$_bu" = 0 ] || fail "BIXI_NOT_ROOT_OWNER $BIXI_DIR uid=$_bu"
  _bm=$(stat -c %a "$BIXI_DIR" 2>/dev/null || true)
  case "$_bm" in ''|*[!0-7]*) fail "BIXI_BAD_MODE $BIXI_DIR $_bm" ;; esac
  [ $((0$_bm & 022)) -eq 0 ] || fail "BIXI_GROUP_OR_OTHER_WRITABLE $BIXI_DIR mode=$_bm"
}

write_unit() {
  cat > "$1" <<'UNIT'
[Unit]
Description=Load bixi tee-fp kernel module for Goodix QTEE fingerprint
DefaultDependencies=no
After=local-fs.target systemd-udev-settle.service
Before=gf3626-qtee-resident.service fprintd.service multi-user.target
ConditionPathExists=/usr/lib/bixi/tee-fp.ko
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'grep -q "^tee_fp " /proc/modules || /usr/bin/insmod /usr/lib/bixi/tee-fp.ko; i=0; while [ ! -e /dev/tee_fp ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i+1)); done; test -e /dev/tee_fp'
[Install]
WantedBy=multi-user.target
UNIT
}

write_dropin() {
  cat > "$1" <<'DROPIN'
[Unit]
Wants=bixi-tee-fp.service
After=bixi-tee-fp.service
DROPIN
}

do_install() {
  case "$KO_SHA" in *[!0-9a-f]*) fail "SHA_INVALID KO_SHA" ;; esac
  [ "${#KO_SHA}" -eq 64 ] || fail "SHA_INVALID KO_SHA"
  check_bixi_dir
  ensure_dir "$UNIT_DIR"
  ensure_dir "$DROPIN_DIR"

  if [ -L "$KO" ]; then fail "SYMLINK $KO"; fi
  if [ -e "$KO" ] && [ ! -f "$KO" ]; then fail "NOT_REGULAR $KO"; fi
  if [ -e "$UNIT" ] && [ ! -f "$UNIT" ]; then fail "NOT_REGULAR $UNIT"; fi
  if [ -L "$UNIT" ]; then fail "SYMLINK $UNIT"; fi
  if [ -e "$DROPIN" ] && [ ! -f "$DROPIN" ]; then fail "NOT_REGULAR $DROPIN"; fi
  if [ -L "$DROPIN" ]; then fail "SYMLINK $DROPIN"; fi

  if [ -f "$KO" ] && echo "$KO_SHA  $KO" | sha256sum -c - >/dev/null 2>&1; then
    echo "KO_REUSED $KO"
  else
    curl -fL "$KO_URL" -o "$WORK/tee-fp.ko" || fail DOWNLOAD_FAILED
    echo "$KO_SHA  $WORK/tee-fp.ko" | sha256sum -c - >/dev/null || fail DOWNLOAD_SHA_MISMATCH
    STAGE_KO=$(mktemp "$BIXI_DIR/.tee-fp.ko.XXXXXXXX") || fail STAGE_FAILED
    cp "$WORK/tee-fp.ko" "$STAGE_KO" || fail STAGE_FAILED
    chmod 644 "$STAGE_KO" || fail CHMOD_FAILED
    echo "$KO_SHA  $STAGE_KO" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
    mv -f "$STAGE_KO" "$KO" || fail RENAME_FAILED
    STAGE_KO=
    echo "$KO_SHA  $KO" | sha256sum -c - >/dev/null || fail KO_VERIFY_FAILED
    echo "KO=$KO"
  fi

  STAGE_UNIT=$(mktemp "$UNIT_DIR/.bixi-tee-fp.service.XXXXXXXX") || fail STAGE_FAILED
  write_unit "$STAGE_UNIT" || fail WRITE_FAILED
  chmod 644 "$STAGE_UNIT" || fail CHMOD_FAILED
  mv -f "$STAGE_UNIT" "$UNIT" || fail RENAME_FAILED
  STAGE_UNIT=
  echo "UNIT=$UNIT"

  STAGE_DROPIN=$(mktemp "$DROPIN_DIR/.79-bixi-tee-fp.conf.XXXXXXXX") || fail STAGE_FAILED
  write_dropin "$STAGE_DROPIN" || fail WRITE_FAILED
  chmod 644 "$STAGE_DROPIN" || fail CHMOD_FAILED
  mv -f "$STAGE_DROPIN" "$DROPIN" || fail RENAME_FAILED
  STAGE_DROPIN=
  echo "DROPIN=$DROPIN"

  systemctl daemon-reload || fail SYSTEMCTL_DAEMON_RELOAD_FAILED
  systemctl enable --now bixi-tee-fp.service || fail SYSTEMCTL_ENABLE_FAILED
  systemctl enable gf3626-qtee-resident.service || fail SYSTEMCTL_ENABLE_RESIDENT_FAILED
  if ! systemctl is-active --quiet gf3626-qtee-resident.service; then
    systemctl start gf3626-qtee-resident.service || fail SYSTEMCTL_START_RESIDENT_FAILED
  fi
  echo "FP_AUTOLOAD_INSTALL_OK"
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
  systemctl disable --now bixi-tee-fp.service 2>/dev/null || true

  _have_ko=0
  if [ -e "$KO" ] || [ -L "$KO" ]; then
    check_regular "$KO"
    echo "$KO_SHA  $KO" | sha256sum -c - >/dev/null || fail "KO_SHA_MISMATCH $KO"
    _have_ko=1
  fi
  remove_file "$UNIT"
  remove_file "$DROPIN"
  if [ "$_have_ko" = 1 ]; then
    rm -f -- "$KO" || fail "RM_FAILED $KO"
    echo "REMOVED $KO"
  else
    echo "ABSENT $KO"
  fi

  systemctl daemon-reload || fail SYSTEMCTL_DAEMON_RELOAD_FAILED
  echo "FP_AUTOLOAD_UNINSTALL_OK"
}

main() {
  [ "$#" -eq 1 ] || usage
  ACTION=$1
  case "$ACTION" in install|uninstall) ;; *) usage ;; esac

  [ "$(id -u)" = 0 ] || fail NOT_ROOT
  need_cmd systemctl
  need_cmd curl
  need_cmd sha256sum
  need_cmd insmod

  WORK=$(mktemp -d /tmp/fp-autoload.XXXXXXXX) || fail NO_TMP
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  if [ "$ACTION" = install ]; then do_install; else do_uninstall; fi
}

main "$@"
