#!/system/bin/sh
# fp81.sh - share the FP80 GF3626 QTEE worker with fprintd.service on Denial (root, bixi, slot _b).
# Usage: fp81.sh install|restore
# install: requires the FP80 install: /usr/lib/bixi/fprint80/gf3626-qtee-worker is
#   a regular, root-owned file, not group/other writable, with the same sha256 as
#   fp80.sh; the gf3626-qtee-resident.service 80-bixi.conf BindReadOnlyPaths
#   mapping; the original /usr/lib/phonewave-fingerprint/gf3626-qtee-worker
#   regular file; and the FP76/77 fprintd drop-ins. Adds only
#   /etc/systemd/system/fprintd.service.d/81-bixi.conf with
#   [Service] BindReadOnlyPaths=/usr/lib/bixi/fprint80/gf3626-qtee-worker:/usr/lib/phonewave-fingerprint/gf3626-qtee-worker
#   so fprintd.service sees the same file (same inode, no copy). Never modifies
#   the FP77 helper or any other config, never starts, reloads or enables a unit.
# restore: remove only an 81-bixi.conf whose content matches exactly.
# Private mktemp dir, refuses a pre-existing denial mount; sync then umount.
# No reboot, no slot switch, no module load, no auth or fingerprint data change.
set -eu
umask 077
LC_ALL=C
export LC_ALL

TMP_BASE=/data/local/tmp
DENIAL_DEV=/dev/block/by-name/denial
MOUNTS_FILE=/proc/mounts
# SHA256 of the bixi-fprint-80 gf3626-qtee-worker, same value as fp80.sh.
WORKER_SHA=7a77c96feca900c2564c7d01e31bfca943a5654d7b761fd03b319e8d4a600f12

WORK=
ROOT=
MOUNTED=0
DEV_REAL=
COMMITTED=0
INSTALLED_CONF=0
STAGE_CONF=
CONFDIR=
CONF=
FP80_WORKER=
FP80_CONF=
ORIG_WORKER=
FP76_CONF=
FP77_CONF=
FP77_HELPER=

usage() { echo "usage: fp81.sh install|restore" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

cleanup() {
  _st=$?
  set +e
  if [ "$_st" -ne 0 ] && [ "$COMMITTED" = 0 ]; then
    if [ "$INSTALLED_CONF" = 1 ] && [ -n "$CONF" ]; then rm -f "$CONF" 2>/dev/null; fi
    if [ -n "$STAGE_CONF" ]; then rm -f "$STAGE_CONF" 2>/dev/null; fi
  fi
  if [ "$MOUNTED" = 1 ] && [ -n "$ROOT" ]; then
    if umount "$ROOT" 2>/dev/null; then MOUNTED=0; else echo "ERROR: umount $ROOT failed" >&2; _st=1; fi
  fi
  # Never recursive-delete: after a failed umount $ROOT may still be mounted.
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -f "$WORK/expected.conf" 2>/dev/null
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

check_top_dirs() {
  check_dir "$ROOT/usr"
  check_dir "$ROOT/usr/lib"
  check_dir "$ROOT/etc"
  check_dir "$ROOT/etc/systemd"
  check_dir "$ROOT/etc/systemd/system"
}

check_owned_dir() {
  check_dir "$1"
  _ou=$(stat -c %u "$1" 2>/dev/null || true)
  [ "$_ou" = 0 ] || fail "NOT_ROOT_OWNER $1 uid=$_ou"
  _om=$(stat -c %a "$1" 2>/dev/null || true)
  case "$_om" in ''|*[!0-7]*) fail "BAD_MODE $1 $_om" ;; esac
  [ $((0$_om & 022)) -eq 0 ] || fail "GROUP_OR_OTHER_WRITABLE $1 mode=$_om"
}

check_fp80_worker() {
  check_regular "$FP80_WORKER"
  _wu=$(stat -c %u "$FP80_WORKER" 2>/dev/null || true)
  [ "$_wu" = 0 ] || fail "FP80_WORKER_NOT_ROOT_OWNER $FP80_WORKER uid=$_wu"
  _wm=$(stat -c %a "$FP80_WORKER" 2>/dev/null || true)
  case "$_wm" in ''|*[!0-7]*) fail "FP80_WORKER_BAD_MODE $FP80_WORKER $_wm" ;; esac
  [ $((0$_wm & 022)) -eq 0 ] || fail "FP80_WORKER_GROUP_OR_OTHER_WRITABLE $FP80_WORKER mode=$_wm"
  echo "$WORKER_SHA  $FP80_WORKER" | sha256sum -c - >/dev/null || fail "FP80_WORKER_SHA_MISMATCH $FP80_WORKER"
}

check_fp80_conf() {
  check_regular "$FP80_CONF"
  grep -qxF '[Service]' "$FP80_CONF" || fail "FP80_CONF_UNEXPECTED $FP80_CONF"
  grep -qxF 'BindReadOnlyPaths=/usr/lib/bixi/fprint80/gf3626-qtee-worker:/usr/lib/phonewave-fingerprint/gf3626-qtee-worker' "$FP80_CONF" || fail "FP80_CONF_MAPPING_BAD $FP80_CONF"
  [ "$(grep -c '^BindReadOnlyPaths=' "$FP80_CONF")" -eq 1 ] || fail "FP80_CONF_UNEXPECTED $FP80_CONF"
}

check_fp80_installed() {
  check_owned_dir "$ROOT/usr/lib/bixi"
  check_owned_dir "$ROOT/usr/lib/bixi/fprint80"
  check_fp80_worker
  check_dir "$ROOT/etc/systemd/system/gf3626-qtee-resident.service.d"
  check_fp80_conf
}

check_orig_worker() {
  check_dir "$ROOT/usr/lib/phonewave-fingerprint"
  check_regular "$ORIG_WORKER"
}

check_fp76_77() {
  check_dir "$ROOT/etc/systemd/system/fprintd.service.d"
  check_regular "$FP76_CONF"
  check_regular "$FP77_CONF"
}

check_fp77_helper() {
  check_regular "$FP77_HELPER"
}

write_conf() {
  cat > "$1" <<'CONF'
# 81-bixi.conf - fp81.sh: share the FP80 GF3626 QTEE worker with fprintd.service (bixi).
[Service]
BindReadOnlyPaths=/usr/lib/bixi/fprint80/gf3626-qtee-worker:/usr/lib/phonewave-fingerprint/gf3626-qtee-worker
CONF
}

do_install() {
  valid_sha "$WORKER_SHA" WORKER_SHA
  check_top_dirs
  check_fp76_77
  check_fp77_helper
  check_fp80_installed
  check_orig_worker
  if [ -L "$CONF" ]; then fail "SYMLINK $CONF"; fi
  if [ -e "$CONF" ]; then fail "CONF_EXISTS $CONF"; fi

  STAGE_CONF=$(mktemp "$CONFDIR/.81-bixi.conf.fp81.XXXXXXXX") || fail STAGE_FAILED
  write_conf "$STAGE_CONF" || fail WRITE_FAILED
  chmod 644 "$STAGE_CONF" || fail CHMOD_FAILED
  mv -f "$STAGE_CONF" "$CONF" || fail RENAME_FAILED
  INSTALLED_CONF=1
  write_conf "$WORK/expected.conf" || fail WRITE_FAILED
  cmp -s "$CONF" "$WORK/expected.conf" || fail CONF_VERIFY_FAILED
  rm -f "$WORK/expected.conf"

  COMMITTED=1
  echo "CONF=$CONF"
}

do_restore() {
  check_top_dirs
  if [ -e "$CONFDIR" ] || [ -L "$CONFDIR" ]; then check_dir "$CONFDIR"; fi
  if [ ! -e "$CONF" ] && [ ! -L "$CONF" ]; then fail NOT_INSTALLED; fi
  check_regular "$CONF"
  write_conf "$WORK/expected.conf" || fail WRITE_FAILED
  cmp -s "$CONF" "$WORK/expected.conf" || fail "CONF_UNEXPECTED $CONF"
  rm -f "$WORK/expected.conf"
  rm -f "$CONF" || fail "RM_FAILED $CONF"
  echo "REMOVED $CONF"
  echo "FP81_RESTORE_REMOVED=1"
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

  WORK=$(mktemp -d "$TMP_BASE/fp81.XXXXXXXX") || fail NO_TMP
  ROOT=$WORK/root
  mkdir "$ROOT" || fail NO_ROOT
  [ "$(readlink -f "$ROOT")" = "$ROOT" ] || fail PATH_ESCAPE

  if _mp=$(denial_mountpoint); then fail "DENIAL_ALREADY_MOUNTED $_mp"; fi
  mount -t ext4 -o rw "$DENIAL_DEV" "$ROOT" || fail MOUNT_FAILED
  MOUNTED=1

  CONFDIR=$ROOT/etc/systemd/system/fprintd.service.d
  CONF=$CONFDIR/81-bixi.conf
  FP80_WORKER=$ROOT/usr/lib/bixi/fprint80/gf3626-qtee-worker
  FP80_CONF=$ROOT/etc/systemd/system/gf3626-qtee-resident.service.d/80-bixi.conf
  ORIG_WORKER=$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker
  FP76_CONF=$CONFDIR/76-bixi.conf
  FP77_CONF=$CONFDIR/77-bixi.conf
  FP77_HELPER=$ROOT/usr/lib/bixi/fprint77/helper

  if [ "$ACTION" = install ]; then do_install; else do_restore; fi

  sync
  umount "$ROOT" || fail "UMOUNT_FAILED $ROOT"
  MOUNTED=0
  if [ "$ACTION" = install ]; then echo "FP81_INSTALL_OK"; else echo "FP81_RESTORE_OK"; fi
}

main "$@"
