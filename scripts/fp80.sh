#!/system/bin/sh
# fp80.sh - private GF3626 QTEE worker for gf3626-qtee-resident.service on Denial (root, bixi, slot _b).
# Usage: fp80.sh install|restore
# install: requires the existing /usr/lib/systemd/system/gf3626-qtee-resident.service
#   unit and the original /usr/lib/phonewave-fingerprint/gf3626-qtee-worker to be
#   a regular file. Downloads the bixi-fprint-80 gf3626-qtee-worker, sha256
#   verifies, installs only at /usr/lib/bixi/fprint80/gf3626-qtee-worker (755),
#   and adds /etc/systemd/system/gf3626-qtee-resident.service.d/80-bixi.conf with
#   [Service] BindReadOnlyPaths=/usr/lib/bixi/fprint80/gf3626-qtee-worker:/usr/lib/phonewave-fingerprint/gf3626-qtee-worker
#   so the private worker applies only inside gf3626-qtee-resident.service. Never
#   modifies the original worker or any other file and never starts or enables a
#   unit. restore: remove exactly those two files.
# Private mktemp dir, refuses a pre-existing denial mount; sync then umount.
# No reboot, no slot switch, no module load, no auth or fingerprint data change.
set -eu
umask 077
LC_ALL=C
export LC_ALL

TMP_BASE=/data/local/tmp
DENIAL_DEV=/dev/block/by-name/denial
MOUNTS_FILE=/proc/mounts
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-fprint-80
# SHA256 of the bixi-fprint-80 gf3626-qtee-worker release file.
WORKER_SHA=7a77c96feca900c2564c7d01e31bfca943a5654d7b761fd03b319e8d4a600f12
WORKER_NAME=gf3626-qtee-worker

WORK=
ROOT=
MOUNTED=0
DEV_REAL=
COMMITTED=0
INSTALLED_WORKER=0
INSTALLED_CONF=0
NEW_DIRS=
STAGE_WORKER=
STAGE_CONF=
LIBDIR=
WORKER=
CONFDIR=
CONF=
ORIG_WORKER=
UNIT=

usage() { echo "usage: fp80.sh install|restore" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

cleanup() {
  _st=$?
  set +e
  if [ "$_st" -ne 0 ] && [ "$COMMITTED" = 0 ]; then
    if [ "$INSTALLED_CONF" = 1 ] && [ -n "$CONF" ]; then rm -f "$CONF" 2>/dev/null; fi
    if [ "$INSTALLED_WORKER" = 1 ] && [ -n "$WORKER" ]; then rm -f "$WORKER" 2>/dev/null; fi
    if [ -n "$STAGE_CONF" ]; then rm -f "$STAGE_CONF" 2>/dev/null; fi
    if [ -n "$STAGE_WORKER" ]; then rm -f "$STAGE_WORKER" 2>/dev/null; fi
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
    rm -f "$WORK/$WORKER_NAME" "$WORK/expected.conf" 2>/dev/null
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

check_unit() {
  check_dir "$ROOT/usr/lib/systemd"
  check_dir "$ROOT/usr/lib/systemd/system"
  check_regular "$UNIT"
  grep -q '^ExecStart=/usr/lib/phonewave-fingerprint/gf3626-qtee-worker' "$UNIT" || fail "UNIT_UNEXPECTED $UNIT"
}

check_orig_worker() {
  check_dir "$ROOT/usr/lib/phonewave-fingerprint"
  check_regular "$ORIG_WORKER"
}

write_conf() {
  cat > "$1" <<'CONF'
# 80-bixi.conf - fp80.sh: private GF3626 QTEE worker for gf3626-qtee-resident.service (bixi).
[Service]
BindReadOnlyPaths=/usr/lib/bixi/fprint80/gf3626-qtee-worker:/usr/lib/phonewave-fingerprint/gf3626-qtee-worker
CONF
}

do_install() {
  valid_sha "$WORKER_SHA" WORKER_SHA
  check_top_dirs
  check_unit
  check_orig_worker
  if [ -e "$ROOT/usr/lib/bixi" ] || [ -L "$ROOT/usr/lib/bixi" ]; then check_bixi_dir; fi
  if [ -L "$LIBDIR" ]; then fail "SYMLINK $LIBDIR"; fi
  if [ -e "$LIBDIR" ]; then fail "LIBDIR_EXISTS $LIBDIR"; fi
  if [ -e "$CONFDIR" ] || [ -L "$CONFDIR" ]; then check_dir "$CONFDIR"; fi
  if [ -L "$WORKER" ]; then fail "SYMLINK $WORKER"; fi
  if [ -e "$WORKER" ]; then fail "WORKER_EXISTS $WORKER"; fi
  if [ -L "$CONF" ]; then fail "SYMLINK $CONF"; fi
  if [ -e "$CONF" ]; then fail "CONF_EXISTS $CONF"; fi

  curl -fL "$BASE/$WORKER_NAME" -o "$WORK/$WORKER_NAME" || fail DOWNLOAD_FAILED
  echo "$WORKER_SHA  $WORK/$WORKER_NAME" | sha256sum -c - >/dev/null || fail DOWNLOAD_SHA_MISMATCH

  ensure_dir "$ROOT/usr/lib/bixi"
  check_bixi_dir
  ensure_dir "$LIBDIR"
  ensure_dir "$CONFDIR"

  STAGE_WORKER=$(mktemp "$LIBDIR/.gf3626-qtee-worker.fp80.XXXXXXXX") || fail STAGE_FAILED
  cp "$WORK/$WORKER_NAME" "$STAGE_WORKER" || fail STAGE_FAILED
  chmod 755 "$STAGE_WORKER" || fail CHMOD_FAILED
  echo "$WORKER_SHA  $STAGE_WORKER" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$STAGE_WORKER" "$WORKER" || fail RENAME_FAILED
  INSTALLED_WORKER=1
  echo "$WORKER_SHA  $WORKER" | sha256sum -c - >/dev/null || fail VERIFY_FAILED

  STAGE_CONF=$(mktemp "$CONFDIR/.80-bixi.conf.fp80.XXXXXXXX") || fail STAGE_FAILED
  write_conf "$STAGE_CONF" || fail WRITE_FAILED
  chmod 644 "$STAGE_CONF" || fail CHMOD_FAILED
  mv -f "$STAGE_CONF" "$CONF" || fail RENAME_FAILED
  INSTALLED_CONF=1
  write_conf "$WORK/expected.conf" || fail WRITE_FAILED
  cmp -s "$CONF" "$WORK/expected.conf" || fail CONF_VERIFY_FAILED
  rm -f "$WORK/expected.conf"

  COMMITTED=1
  echo "WORKER_SHA256=$WORKER_SHA"
  echo "WORKER=$WORKER"
  echo "CONF=$CONF"
}

do_restore() {
  valid_sha "$WORKER_SHA" WORKER_SHA
  check_top_dirs
  if [ -e "$ROOT/usr/lib/bixi" ] || [ -L "$ROOT/usr/lib/bixi" ]; then check_dir "$ROOT/usr/lib/bixi"; fi
  if [ -e "$LIBDIR" ] || [ -L "$LIBDIR" ]; then check_dir "$LIBDIR"; fi
  if [ -e "$CONFDIR" ] || [ -L "$CONFDIR" ]; then check_dir "$CONFDIR"; fi

  # Validate every present file before removing anything.
  _have=0
  if [ -e "$WORKER" ] || [ -L "$WORKER" ]; then
    check_regular "$WORKER"
    echo "$WORKER_SHA  $WORKER" | sha256sum -c - >/dev/null || fail "WORKER_SHA_MISMATCH $WORKER"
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
  if [ -e "$WORKER" ] || [ -L "$WORKER" ]; then
    rm -f "$WORKER" || fail "RM_FAILED $WORKER"
    echo "REMOVED $WORKER"
    _n=$((_n + 1))
  else
    echo "ABSENT $WORKER"
  fi
  if [ -e "$CONF" ] || [ -L "$CONF" ]; then
    rm -f "$CONF" || fail "RM_FAILED $CONF"
    echo "REMOVED $CONF"
    _n=$((_n + 1))
  else
    echo "ABSENT $CONF"
  fi
  rmdir "$LIBDIR" 2>/dev/null || :
  echo "FP80_RESTORE_REMOVED=$_n"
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

  WORK=$(mktemp -d "$TMP_BASE/fp80.XXXXXXXX") || fail NO_TMP
  ROOT=$WORK/root
  mkdir "$ROOT" || fail NO_ROOT
  [ "$(readlink -f "$ROOT")" = "$ROOT" ] || fail PATH_ESCAPE

  if _mp=$(denial_mountpoint); then fail "DENIAL_ALREADY_MOUNTED $_mp"; fi
  mount -t ext4 -o rw "$DENIAL_DEV" "$ROOT" || fail MOUNT_FAILED
  MOUNTED=1

  LIBDIR=$ROOT/usr/lib/bixi/fprint80
  WORKER=$LIBDIR/$WORKER_NAME
  CONFDIR=$ROOT/etc/systemd/system/gf3626-qtee-resident.service.d
  CONF=$CONFDIR/80-bixi.conf
  UNIT=$ROOT/usr/lib/systemd/system/gf3626-qtee-resident.service
  ORIG_WORKER=$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker

  if [ "$ACTION" = install ]; then do_install; else do_restore; fi

  sync
  umount "$ROOT" || fail "UMOUNT_FAILED $ROOT"
  MOUNTED=0
  if [ "$ACTION" = install ]; then echo "FP80_INSTALL_OK"; else echo "FP80_RESTORE_OK"; fi
}

main "$@"
