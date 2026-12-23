#!/system/bin/sh
# fp76.sh - private libfprint for fprintd on Denial (root, bixi, slot _b).
# Usage: fp76.sh install|restore
# install: download the bixi-fprint-76 libfprint-2.so.2, sha256 verify, install
#   only at /usr/lib/bixi/fprint76/libfprint-2.so.2 (644), and add
#   /etc/systemd/system/fprintd.service.d/76-bixi.conf with
#   Environment=LD_LIBRARY_PATH=/usr/lib/bixi/fprint76 for fprintd.service.
#   Refuses a pre-existing path, including any existing LIBDIR; /usr/lib/bixi
#   must be root-owned and not group/other writable. Never replaces a system
#   library or any other file. restore: remove exactly those two files.
# Private mktemp dir, refuses a pre-existing denial mount; sync then umount.
# No reboot, no slot switch, no module load, no auth or fingerprint data change.
set -eu
umask 077
LC_ALL=C
export LC_ALL

TMP_BASE=/data/local/tmp
DENIAL_DEV=/dev/block/by-name/denial
MOUNTS_FILE=/proc/mounts
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-fprint-76
# SHA256 of the bixi-fprint-76 libfprint-2.so.2 release file.
LIB_SHA=cdd1e12078babd7fa04e151bee15dc58f71f50e8e306be38c07930384d9a0d11
LIB_NAME=libfprint-2.so.2

WORK=
ROOT=
MOUNTED=0
DEV_REAL=
COMMITTED=0
INSTALLED_LIB=0
INSTALLED_CONF=0
NEW_DIRS=
STAGE_LIB=
STAGE_CONF=
LIBDIR=
LIB=
CONFDIR=
CONF=

usage() { echo "usage: fp76.sh install|restore" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

cleanup() {
  _st=$?
  set +e
  if [ "$_st" -ne 0 ] && [ "$COMMITTED" = 0 ]; then
    if [ "$INSTALLED_CONF" = 1 ] && [ -n "$CONF" ]; then rm -f "$CONF" 2>/dev/null; fi
    if [ "$INSTALLED_LIB" = 1 ] && [ -n "$LIB" ]; then rm -f "$LIB" 2>/dev/null; fi
    if [ -n "$STAGE_CONF" ]; then rm -f "$STAGE_CONF" 2>/dev/null; fi
    if [ -n "$STAGE_LIB" ]; then rm -f "$STAGE_LIB" 2>/dev/null; fi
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
    rm -f "$WORK/$LIB_NAME" "$WORK/expected.conf" 2>/dev/null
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
  check_dir "$ROOT/etc/systemd"
  check_dir "$ROOT/etc/systemd/system"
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
# 76-bixi.conf - fp76.sh: private libfprint for fprintd.service (bixi).
[Service]
Environment=LD_LIBRARY_PATH=/usr/lib/bixi/fprint76
CONF
}

do_install() {
  valid_sha "$LIB_SHA" LIB_SHA
  check_top_dirs
  if [ -e "$ROOT/usr/lib/bixi" ] || [ -L "$ROOT/usr/lib/bixi" ]; then
    check_dir "$ROOT/usr/lib/bixi"
    check_bixi_dir
  fi
  if [ -L "$LIBDIR" ]; then fail "SYMLINK $LIBDIR"; fi
  if [ -e "$LIBDIR" ]; then fail "LIBDIR_EXISTS $LIBDIR"; fi
  if [ -e "$CONFDIR" ] || [ -L "$CONFDIR" ]; then check_dir "$CONFDIR"; fi
  if [ -L "$LIB" ]; then fail "SYMLINK $LIB"; fi
  if [ -e "$LIB" ]; then fail "LIB_EXISTS $LIB"; fi
  if [ -L "$CONF" ]; then fail "SYMLINK $CONF"; fi
  if [ -e "$CONF" ]; then fail "CONF_EXISTS $CONF"; fi

  curl -fL "$BASE/$LIB_NAME" -o "$WORK/$LIB_NAME" || fail DOWNLOAD_FAILED
  echo "$LIB_SHA  $WORK/$LIB_NAME" | sha256sum -c - >/dev/null || fail DOWNLOAD_SHA_MISMATCH

  ensure_dir "$ROOT/usr/lib/bixi"
  check_bixi_dir
  ensure_dir "$LIBDIR"
  ensure_dir "$CONFDIR"

  STAGE_LIB=$(mktemp "$LIBDIR/.libfprint-2.so.2.fp76.XXXXXXXX") || fail STAGE_FAILED
  cp "$WORK/$LIB_NAME" "$STAGE_LIB" || fail STAGE_FAILED
  chmod 644 "$STAGE_LIB" || fail CHMOD_FAILED
  echo "$LIB_SHA  $STAGE_LIB" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$STAGE_LIB" "$LIB" || fail RENAME_FAILED
  INSTALLED_LIB=1
  echo "$LIB_SHA  $LIB" | sha256sum -c - >/dev/null || fail VERIFY_FAILED

  STAGE_CONF=$(mktemp "$CONFDIR/.76-bixi.conf.fp76.XXXXXXXX") || fail STAGE_FAILED
  write_conf "$STAGE_CONF" || fail WRITE_FAILED
  chmod 644 "$STAGE_CONF" || fail CHMOD_FAILED
  mv -f "$STAGE_CONF" "$CONF" || fail RENAME_FAILED
  INSTALLED_CONF=1
  write_conf "$WORK/expected.conf" || fail WRITE_FAILED
  cmp -s "$CONF" "$WORK/expected.conf" || fail CONF_VERIFY_FAILED
  rm -f "$WORK/expected.conf"

  COMMITTED=1
  echo "LIB_SHA256=$LIB_SHA"
  echo "LIB=$LIB"
  echo "CONF=$CONF"
}

do_restore() {
  valid_sha "$LIB_SHA" LIB_SHA
  check_top_dirs
  if [ -e "$ROOT/usr/lib/bixi" ] || [ -L "$ROOT/usr/lib/bixi" ]; then check_dir "$ROOT/usr/lib/bixi"; fi
  if [ -e "$LIBDIR" ] || [ -L "$LIBDIR" ]; then check_dir "$LIBDIR"; fi
  if [ -e "$CONFDIR" ] || [ -L "$CONFDIR" ]; then check_dir "$CONFDIR"; fi

  # Validate every present file before removing anything.
  _have=0
  if [ -e "$LIB" ] || [ -L "$LIB" ]; then
    check_regular "$LIB"
    echo "$LIB_SHA  $LIB" | sha256sum -c - >/dev/null || fail "LIB_SHA_MISMATCH $LIB"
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
  if [ -e "$LIB" ] || [ -L "$LIB" ]; then
    rm -f "$LIB" || fail "RM_FAILED $LIB"
    echo "REMOVED $LIB"
    _n=$((_n + 1))
  else
    echo "ABSENT $LIB"
  fi
  if [ -e "$CONF" ] || [ -L "$CONF" ]; then
    rm -f "$CONF" || fail "RM_FAILED $CONF"
    echo "REMOVED $CONF"
    _n=$((_n + 1))
  else
    echo "ABSENT $CONF"
  fi
  rmdir "$LIBDIR" 2>/dev/null || :
  echo "FP76_RESTORE_REMOVED=$_n"
}

main() {
  [ "$#" -eq 1 ] || usage
  ACTION=$1
  case "$ACTION" in install|restore) ;; *) usage ;; esac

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

  WORK=$(mktemp -d "$TMP_BASE/fp76.XXXXXXXX") || fail NO_TMP
  ROOT=$WORK/root
  mkdir "$ROOT" || fail NO_ROOT
  [ "$(readlink -f "$ROOT")" = "$ROOT" ] || fail PATH_ESCAPE

  if _mp=$(denial_mountpoint); then fail "DENIAL_ALREADY_MOUNTED $_mp"; fi
  mount -t ext4 -o rw "$DENIAL_DEV" "$ROOT" || fail MOUNT_FAILED
  MOUNTED=1

  LIBDIR=$ROOT/usr/lib/bixi/fprint76
  LIB=$LIBDIR/$LIB_NAME
  CONFDIR=$ROOT/etc/systemd/system/fprintd.service.d
  CONF=$CONFDIR/76-bixi.conf

  if [ "$ACTION" = install ]; then do_install; else do_restore; fi

  sync
  umount "$ROOT" || fail "UMOUNT_FAILED $ROOT"
  MOUNTED=0
  if [ "$ACTION" = install ]; then echo "FP76_INSTALL_OK"; else echo "FP76_RESTORE_OK"; fi
}

main "$@"
