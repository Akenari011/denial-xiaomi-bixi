#!/system/bin/sh
# install_ipa_mod85.sh - install/uninstall the patched bixi IPA module (root, bixi, slot _b).
# Usage: install_ipa_mod85.sh install|uninstall
# install: download bixi-ipa-85 ipa.ko, sha256 verify, atomically install it to
#   /usr/lib/bixi/ipa.ko (644, refusing any existing file) and atomically write
#   /etc/modprobe.d/bixi-ipa85.conf (644, creating /etc/modprobe.d 755 if
#   missing) so the module is loaded on 7.3.7-devices18-bixi.
# uninstall: verify content/SHA and remove exactly those two files; delete no
#   directory.
# Private mktemp dir, refuses a pre-existing denial mount; sync then umount.
# No reboot, no slot switch. Never recursive-delete.
set -eu
umask 077
LC_ALL=C
export LC_ALL

TMP_BASE=/data/local/tmp
DENIAL_DEV=/dev/block/by-name/denial
MOUNTS_FILE=/proc/mounts
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-ipa-85
# SHA256 of the bixi-ipa-85 ipa.ko release file.
KO_SHA=6d7455ed8312bce5ea677db603bce2d518a2d9a9c316dae9b3dbfcbb4a7b805a
KO_NAME=ipa.ko
CONF_NAME=bixi-ipa85.conf

WORK=
ROOT=
MOUNTED=0
DEV_REAL=
COMMITTED=0
INSTALLED_KO=0
INSTALLED_CONF=0
NEW_DIRS=
STAGE_KO=
STAGE_CONF=
BIXI_DIR=
KO=
MODPROBE_DIR=
CONF=

usage() { echo "usage: install_ipa_mod85.sh install|uninstall" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

cleanup() {
  _st=$?
  set +e
  if [ "$_st" -ne 0 ] && [ "$COMMITTED" = 0 ]; then
    if [ "$INSTALLED_CONF" = 1 ] && [ -n "$CONF" ]; then rm -f "$CONF" 2>/dev/null; fi
    if [ "$INSTALLED_KO" = 1 ] && [ -n "$KO" ]; then rm -f "$KO" 2>/dev/null; fi
    if [ -n "$STAGE_CONF" ]; then rm -f "$STAGE_CONF" 2>/dev/null; fi
    if [ -n "$STAGE_KO" ]; then rm -f "$STAGE_KO" 2>/dev/null; fi
    if [ -n "$NEW_DIRS" ]; then
      for _i in 1 2 3 4 5 6; do
        for _d in $NEW_DIRS; do rmdir "$_d" 2>/dev/null; done
      done
    fi
  fi
  if [ "$MOUNTED" = 1 ] && [ -n "$ROOT" ]; then
    if umount "$ROOT" 2>/dev/null; then MOUNTED=0; else echo "ERROR: umount $ROOT failed" >&2; _st=1; fi
  fi
  # Never recursive-delete: after a failed umount $ROOT may still be mounted.
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -f "$WORK/$KO_NAME" "$WORK/expected.conf" 2>/dev/null
    if [ "$MOUNTED" = 0 ]; then
      rmdir "$ROOT" 2>/dev/null
      rmdir "$WORK" 2>/dev/null
    fi
  fi
  exit $_st
}

denial_mountpoint() {
  while read -r _s _m _t _o _r; do
    if [ "$_m" = "$ROOT" ] || [ "$_s" = "$DENIAL_DEV" ]; then printf '%s\n' "$_m"; return 0; fi
    if [ -n "$DEV_REAL" ] && [ "$_s" = "$DEV_REAL" ]; then printf '%s\n' "$_m"; return 0; fi
  done < "$MOUNTS_FILE"
  return 1
}

check_regular() {
  [ ! -L "$1" ] || fail "SYMLINK $1"
  [ -f "$1" ] || fail "MISSING $1"
  [ "$(readlink -f "$1" 2>/dev/null || true)" = "$1" ] || fail "PATH_ESCAPE $1"
}

check_dir() {
  [ ! -L "$1" ] || fail "SYMLINK $1"
  [ -d "$1" ] || fail "MISSING $1"
  [ "$(readlink -f "$1" 2>/dev/null || true)" = "$1" ] || fail "PATH_ESCAPE $1"
}

valid_sha() {
  case "$1" in *[!0-9a-f]*) fail "SHA_INVALID $2" ;; esac
  [ "${#1}" -eq 64 ] || fail "SHA_INVALID $2"
}

ensure_dir() {
  if [ -e "$1" ] || [ -L "$1" ]; then check_dir "$1"; return 0; fi
  _edp=${1%/*}
  [ -n "$_edp" ] || fail "PATH_ESCAPE $1"
  ensure_dir "$_edp"
  mkdir "$1" || fail MKDIR_FAILED
  chmod 755 "$1" || fail CHMOD_FAILED
  check_dir "$1"
  NEW_DIRS="$NEW_DIRS $1"
}

check_top_dirs() {
  check_dir "$ROOT/usr"
  check_dir "$ROOT/usr/lib"
  check_dir "$ROOT/etc"
}

check_bixi_dir() {
  _bd=$ROOT/usr/lib/bixi
  check_dir "$_bd"
  _bu=$(stat -c %u "$_bd" 2>/dev/null || true)
  [ "$_bu" = 0 ] || fail "BIXI_NOT_ROOT_OWNER $_bd uid=$_bu"
  _bm=$(stat -c %a "$_bd" 2>/dev/null || true)
  case "$_bm" in ''|*[!0-7]*) fail "BIXI_BAD_MODE $_bd $_bm" ;; esac
  [ $((0$_bm & 022)) -eq 0 ] || fail "BIXI_GROUP_OR_OTHER_WRITABLE $_bd mode=$_bm"
}

write_conf() {
  cat > "$1" <<'CONF'
# bixi-ipa85.conf - load patched IPA module (IPA_STATUS_MASK_TAG_VALID fix) on 7.3.7-devices18-bixi
install ipa /bin/sh -c 'if [ "$(uname -r)" = "7.3.7-devices18-bixi" ] && [ -f /usr/lib/bixi/ipa.ko ]; then /usr/bin/modprobe qcom_common && /usr/bin/insmod /usr/lib/bixi/ipa.ko && exit 0; fi; exec /usr/bin/modprobe --ignore-install ipa'
CONF
}

do_install() {
  valid_sha "$KO_SHA" KO_SHA
  check_top_dirs
  check_bixi_dir
  if [ -e "$MODPROBE_DIR" ] || [ -L "$MODPROBE_DIR" ]; then check_dir "$MODPROBE_DIR"; fi
  if [ -L "$KO" ]; then fail "SYMLINK $KO"; fi
  if [ -e "$KO" ]; then fail "KO_EXISTS $KO (run uninstall first)"; fi
  if [ -L "$CONF" ]; then fail "SYMLINK $CONF"; fi
  if [ -e "$CONF" ]; then fail "CONF_EXISTS $CONF (run uninstall first)"; fi

  curl -fL "$BASE/$KO_NAME" -o "$WORK/$KO_NAME" || fail DOWNLOAD_FAILED
  echo "$KO_SHA  $WORK/$KO_NAME" | sha256sum -c - >/dev/null || fail DOWNLOAD_SHA_MISMATCH

  ensure_dir "$MODPROBE_DIR"

  STAGE_KO=$(mktemp "$BIXI_DIR/.$KO_NAME.ipa85.XXXXXXXX") || fail STAGE_FAILED
  cp "$WORK/$KO_NAME" "$STAGE_KO" || fail STAGE_FAILED
  chmod 644 "$STAGE_KO" || fail CHMOD_FAILED
  echo "$KO_SHA  $STAGE_KO" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$STAGE_KO" "$KO" || fail RENAME_FAILED
  INSTALLED_KO=1
  echo "$KO_SHA  $KO" | sha256sum -c - >/dev/null || fail VERIFY_FAILED

  STAGE_CONF=$(mktemp "$MODPROBE_DIR/.$CONF_NAME.ipa85.XXXXXXXX") || fail STAGE_FAILED
  write_conf "$STAGE_CONF" || fail WRITE_FAILED
  chmod 644 "$STAGE_CONF" || fail CHMOD_FAILED
  mv -f "$STAGE_CONF" "$CONF" || fail RENAME_FAILED
  INSTALLED_CONF=1
  write_conf "$WORK/expected.conf" || fail WRITE_FAILED
  cmp -s "$CONF" "$WORK/expected.conf" || fail CONF_VERIFY_FAILED
  rm -f "$WORK/expected.conf"

  COMMITTED=1
  echo "KO_SHA256=$KO_SHA"
  echo "KO=$KO"
  echo "CONF=$CONF"
}

do_uninstall() {
  check_top_dirs
  if [ -e "$BIXI_DIR" ] || [ -L "$BIXI_DIR" ]; then check_bixi_dir; fi
  _have=0
  if [ -e "$KO" ] || [ -L "$KO" ]; then
    check_regular "$KO"
    echo "$KO_SHA  $KO" | sha256sum -c - >/dev/null || fail "KO_SHA_MISMATCH $KO"
    _have=1
  fi
  if [ -e "$CONF" ] || [ -L "$CONF" ]; then
    check_regular "$CONF"
    write_conf "$WORK/expected.conf" || fail WRITE_FAILED
    cmp -s "$CONF" "$WORK/expected.conf" || fail "CONF_UNEXPECTED $CONF"
    rm -f "$WORK/expected.conf"
    _have=1
  fi
  [ "$_have" -eq 1 ] || fail NOT_INSTALLED

  _n=0
  if [ -e "$KO" ] || [ -L "$KO" ]; then
    rm -f "$KO" || fail "RM_FAILED $KO"
    echo "REMOVED $KO"
    _n=$((_n + 1))
  else
    echo "ABSENT $KO"
  fi
  if [ -e "$CONF" ] || [ -L "$CONF" ]; then
    rm -f "$CONF" || fail "RM_FAILED $CONF"
    echo "REMOVED $CONF"
    _n=$((_n + 1))
  else
    echo "ABSENT $CONF"
  fi
  echo "IPA_MOD85_UNINSTALL_REMOVED=$_n"
}

main() {
  [ "$#" -eq 1 ] || usage
  ACTION=$1
  case "$ACTION" in install|uninstall) ;; *) usage ;; esac

  [ "$(id -u)" = 0 ] || fail NOT_ROOT
  [ "$(getprop ro.product.device 2>/dev/null || true)" = bixi ] || fail NOT_BIXI
  [ "$(getprop ro.boot.slot_suffix 2>/dev/null || true)" = _b ] || fail NOT_SLOT_B
  [ -e "$DENIAL_DEV" ] || fail "MISSING_DENIAL_DEV $DENIAL_DEV"
  [ -d "$TMP_BASE" ] || fail "MISSING_TMP_BASE $TMP_BASE"
  [ -r "$MOUNTS_FILE" ] || fail "UNREADABLE_MOUNTS $MOUNTS_FILE"
  DEV_REAL=$(readlink -f "$DENIAL_DEV" 2>/dev/null || true)

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  WORK=$(mktemp -d "$TMP_BASE/ipa-mod85.XXXXXXXX") || fail NO_TMP
  ROOT=$WORK/root
  mkdir "$ROOT" || fail NO_ROOT
  [ "$(readlink -f "$ROOT")" = "$ROOT" ] || fail PATH_ESCAPE

  if _mp=$(denial_mountpoint); then fail "DENIAL_ALREADY_MOUNTED $_mp"; fi
  mount -t ext4 -o rw "$DENIAL_DEV" "$ROOT" || fail MOUNT_FAILED
  MOUNTED=1

  BIXI_DIR=$ROOT/usr/lib/bixi
  KO=$BIXI_DIR/$KO_NAME
  MODPROBE_DIR=$ROOT/etc/modprobe.d
  CONF=$MODPROBE_DIR/$CONF_NAME

  if [ "$ACTION" = install ]; then do_install; else do_uninstall; fi

  sync
  umount "$ROOT" || fail "UMOUNT_FAILED $ROOT"
  MOUNTED=0
  if [ "$ACTION" = install ]; then echo "IPA_MOD85_INSTALL_OK"; else echo "IPA_MOD85_UNINSTALL_OK"; fi
}

main "$@"
