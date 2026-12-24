#!/system/bin/sh
# fp92.sh - FP92 GF3626 QTEE worker update for the private FP80 install (root, bixi, slot _b).
# Usage: fp92.sh install|restore
# install: only for an existing FP80+81 install (FP80, FP82, FP83, FP84, FP85, FP86, FP87, FP88, FP89, FP90 or FP91 current worker).
#   Requires the private /usr/lib/bixi/fprint80/gf3626-qtee-worker regular file
#   with hash matching FP80, FP82, FP83, FP84, FP85, FP86, FP87, FP88, FP89, FP90 or FP91 and both drop-ins
#   (gf3626-qtee-resident.service.d/80-bixi.conf and
#   fprintd.service.d/81-bixi.conf) mapping the same FP80 path to
#   /usr/lib/phonewave-fingerprint/gf3626-qtee-worker. Downloads the
#   bixi-fprint-92 gf3626-qtee-worker, sha256 verifies, backs the original up in
#   place to gf3626-qtee-worker.bak-pre92 plus gf3626-qtee-worker.bak-pre92.sha256
#   (refuses existing backups) and atomically replaces the private FP80 worker.
#   Never modifies the system worker, configs, auth or storage; never starts,
#   reloads or enables a unit. restore verifies the FP92 worker, .bak-pre92 and
#   .bak-pre92.sha256, then atomically restores the original.
set -eu
umask 077
LC_ALL=C
export LC_ALL

TMP_BASE=/data/local/tmp
DENIAL_DEV=/dev/block/by-name/denial
MOUNTS_FILE=/proc/mounts
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-fprint-92
# SHA256 of the bixi-fprint-92 gf3626-qtee-worker release file.
WORKER_SHA=92ecfcb6120c91aa5df5f0595c4994361be826387f673847356ae7396d7106e0
WORKER_NAME=gf3626-qtee-worker
# SHA256 of the original FP80 gf3626-qtee-worker (same as fp80.sh).
FP80_SHA=7a77c96feca900c2564c7d01e31bfca943a5654d7b761fd03b319e8d4a600f12
# SHA256 of the FP82 gf3626-qtee-worker (same as fp82.sh).
FP82_SHA=3d6c5d2130595fc0e9aee334a73f69528695b8f5ad46d17ee607cedbfc540c40
# SHA256 of the FP83 gf3626-qtee-worker (same as fp83.sh).
FP83_SHA=7046ad8a854b527d8b000fd5d49b37ca30254fa9340c2394f0d823f9fdd436e6
# SHA256 of the FP84 gf3626-qtee-worker (same as fp84.sh).
FP84_SHA=4a77d3a48e6181397c72fc39606a6b8af14530e18124f0725fe2608e27c12edc
# SHA256 of the FP85 gf3626-qtee-worker (same as fp85.sh).
FP85_SHA=14d04ab4c185835bb082e26e6c469bb131dadc663eefa17a2ed5f1fec1cd29b6
# SHA256 of the FP86 gf3626-qtee-worker (same as fp86.sh).
FP86_SHA=3e18eba4e9ed759b4343acc4a20036735db6b2ebcc9d41a3383327b812067773
# SHA256 of the FP87 gf3626-qtee-worker (same as fp87.sh).
FP87_SHA=1941590f064a886f5277afebc2df23fdac14235af1df37cebe84a84b9e9ba47f
# SHA256 of the FP88 gf3626-qtee-worker (same as fp88.sh).
FP88_SHA=23848329e56e42ebc3e5a963e377884465c8cf0bf7e7255154a07fd1c4307925
# SHA256 of the FP89 gf3626-qtee-worker (same as fp89.sh).
FP89_SHA=8c63a06aaafe2cd5c6d5b6e25650bae89eb0295ee97842e8c6edd891865b25fb
# SHA256 of the FP90 gf3626-qtee-worker (same as fp90.sh).
FP90_SHA=83915f6caa2dc4f38a98463ab479530a8fce9ed7d788d2ede99e9fd34c74c99e
# SHA256 of the FP91 gf3626-qtee-worker (same as fp91.sh).
FP91_SHA=c397517bf1288e5ef0a4b05f15aadca2e82cf46b156b05c0791fbf86c71797a9

WORK=
ROOT=
MOUNTED=0
DEV_REAL=
COMMITTED=0
INSTALLED_NEW=0
MADE_BAK=0
MADE_SHAFILE=0
STAGE_NEW=
STAGE_BAK=
STAGE_SHA=
FP80_DIR=
FP80_WORKER=
BAK=
SHAFILE=
OLD_SHA=
FP80_CONF=
FP81_CONF=
ORIG_WORKER=

usage() { echo "usage: fp92.sh install|restore" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

cleanup() {
  _st=$?
  set +e
  if [ "$_st" -ne 0 ] && [ "$COMMITTED" = 0 ]; then
    if [ "$INSTALLED_NEW" = 1 ] && [ -n "$BAK" ] && [ -f "$BAK" ]; then
      if cp "$BAK" "$FP80_WORKER" 2>/dev/null; then chmod 755 "$FP80_WORKER" 2>/dev/null; fi
    fi
    if [ -n "$STAGE_NEW" ]; then rm -f "$STAGE_NEW" 2>/dev/null; fi
    if [ -n "$STAGE_BAK" ]; then rm -f "$STAGE_BAK" 2>/dev/null; fi
    if [ -n "$STAGE_SHA" ]; then rm -f "$STAGE_SHA" 2>/dev/null; fi
    if [ "$MADE_BAK" = 1 ] && [ -n "$BAK" ]; then rm -f "$BAK" 2>/dev/null; fi
    if [ "$MADE_SHAFILE" = 1 ] && [ -n "$SHAFILE" ]; then rm -f "$SHAFILE" 2>/dev/null; fi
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

check_owned_file() {
  check_regular "$1"
  _fu=$(stat -c %u "$1" 2>/dev/null || true)
  [ "$_fu" = 0 ] || fail "NOT_ROOT_OWNER $1 uid=$_fu"
  _fm=$(stat -c %a "$1" 2>/dev/null || true)
  case "$_fm" in ''|*[!0-7]*) fail "BAD_MODE $1 $_fm" ;; esac
  [ $((0$_fm & 022)) -eq 0 ] || fail "GROUP_OR_OTHER_WRITABLE $1 mode=$_fm"
}

check_dropin() {
  _dp=$1
  _dn=$2
  check_regular "$_dp"
  grep -qxF '[Service]' "$_dp" || fail "DROPIN_UNEXPECTED $_dn $_dp"
  grep -qxF 'BindReadOnlyPaths=/usr/lib/bixi/fprint80/gf3626-qtee-worker:/usr/lib/phonewave-fingerprint/gf3626-qtee-worker' "$_dp" || fail "DROPIN_MAPPING_BAD $_dn $_dp"
  [ "$(grep -c '^BindReadOnlyPaths=' "$_dp")" -eq 1 ] || fail "DROPIN_UNEXPECTED $_dn $_dp"
}

check_orig_worker() {
  check_dir "$ROOT/usr/lib/phonewave-fingerprint"
  check_regular "$ORIG_WORKER"
}

check_fp80_81_installed() {
  check_owned_dir "$ROOT/usr/lib/bixi"
  check_owned_dir "$FP80_DIR"
  check_owned_file "$FP80_WORKER"
  OLD_SHA=$(sha256sum "$FP80_WORKER" | cut -d' ' -f1)
  if [ "$OLD_SHA" != "$FP80_SHA" ] && [ "$OLD_SHA" != "$FP82_SHA" ] && [ "$OLD_SHA" != "$FP83_SHA" ] && [ "$OLD_SHA" != "$FP84_SHA" ] && [ "$OLD_SHA" != "$FP85_SHA" ] && [ "$OLD_SHA" != "$FP86_SHA" ] && [ "$OLD_SHA" != "$FP87_SHA" ] && [ "$OLD_SHA" != "$FP88_SHA" ] && [ "$OLD_SHA" != "$FP89_SHA" ] && [ "$OLD_SHA" != "$FP90_SHA" ] && [ "$OLD_SHA" != "$FP91_SHA" ]; then fail "WORKER_SHA_UNSUPPORTED $FP80_WORKER $OLD_SHA"; fi
  check_dir "$ROOT/etc/systemd/system/gf3626-qtee-resident.service.d"
  check_dir "$ROOT/etc/systemd/system/fprintd.service.d"
  check_dropin "$FP80_CONF" 80-bixi.conf
  check_dropin "$FP81_CONF" 81-bixi.conf
  check_orig_worker
}

do_install() {
  valid_sha "$WORKER_SHA" WORKER_SHA
  check_top_dirs
  check_fp80_81_installed
  if [ -e "$BAK" ] || [ -L "$BAK" ]; then fail "BACKUP_EXISTS $BAK"; fi
  if [ -e "$SHAFILE" ] || [ -L "$SHAFILE" ]; then fail "SHAFILE_EXISTS $SHAFILE"; fi

  curl -fL "$BASE/$WORKER_NAME" -o "$WORK/$WORKER_NAME" || fail DOWNLOAD_FAILED
  echo "$WORKER_SHA  $WORK/$WORKER_NAME" | sha256sum -c - >/dev/null || fail DOWNLOAD_SHA_MISMATCH

  STAGE_BAK=$(mktemp "$FP80_DIR/.gf3626-qtee-worker.bak-pre92.fp92.XXXXXXXX") || fail STAGE_FAILED
  cp "$FP80_WORKER" "$STAGE_BAK" || fail STAGE_FAILED
  chmod 755 "$STAGE_BAK" || fail CHMOD_FAILED
  echo "$OLD_SHA  $STAGE_BAK" | sha256sum -c - >/dev/null || fail STAGE_BAK_SHA_MISMATCH
  mv -f "$STAGE_BAK" "$BAK" || fail RENAME_FAILED
  MADE_BAK=1
  echo "$OLD_SHA  $BAK" | sha256sum -c - >/dev/null || fail BACKUP_VERIFY_FAILED

  STAGE_SHA=$(mktemp "$FP80_DIR/.gf3626-qtee-worker.bak-pre92.sha256.fp92.XXXXXXXX") || fail STAGE_FAILED
  printf '%s  %s\n' "$OLD_SHA" "gf3626-qtee-worker.bak-pre92" > "$STAGE_SHA" || fail WRITE_FAILED
  chmod 644 "$STAGE_SHA" || fail CHMOD_FAILED
  mv -f "$STAGE_SHA" "$SHAFILE" || fail RENAME_FAILED
  MADE_SHAFILE=1
  [ "$(cut -d' ' -f1 "$SHAFILE" 2>/dev/null || true)" = "$OLD_SHA" ] || fail SHAFILE_VERIFY_FAILED

  STAGE_NEW=$(mktemp "$FP80_DIR/.gf3626-qtee-worker.fp92.XXXXXXXX") || fail STAGE_FAILED
  cp "$WORK/$WORKER_NAME" "$STAGE_NEW" || fail STAGE_FAILED
  chmod 755 "$STAGE_NEW" || fail CHMOD_FAILED
  echo "$WORKER_SHA  $STAGE_NEW" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$STAGE_NEW" "$FP80_WORKER" || fail RENAME_FAILED
  INSTALLED_NEW=1
  echo "$WORKER_SHA  $FP80_WORKER" | sha256sum -c - >/dev/null || fail VERIFY_FAILED
  echo "$OLD_SHA  $BAK" | sha256sum -c - >/dev/null || fail BACKUP_VERIFY_FAILED

  COMMITTED=1
  echo "WORKER_SHA256=$WORKER_SHA"
  echo "WORKER=$FP80_WORKER"
  echo "BACKUP=$BAK"
  echo "SHAFILE=$SHAFILE"
}

do_restore() {
  check_top_dirs
  if [ -e "$ROOT/usr/lib/bixi" ] || [ -L "$ROOT/usr/lib/bixi" ]; then check_dir "$ROOT/usr/lib/bixi"; fi
  if [ -e "$FP80_DIR" ] || [ -L "$FP80_DIR" ]; then check_dir "$FP80_DIR"; fi
  if [ ! -e "$BAK" ] && [ ! -L "$BAK" ]; then fail NOT_INSTALLED; fi
  check_regular "$FP80_WORKER"
  check_regular "$BAK"
  check_regular "$SHAFILE"
  echo "$WORKER_SHA  $FP80_WORKER" | sha256sum -c - >/dev/null || fail "WORKER_SHA_MISMATCH $FP80_WORKER"
  _rec=$(cut -d' ' -f1 "$SHAFILE" 2>/dev/null || true)
  valid_sha "$_rec" SHAFILE
  if [ "$_rec" != "$FP80_SHA" ] && [ "$_rec" != "$FP82_SHA" ] && [ "$_rec" != "$FP83_SHA" ] && [ "$_rec" != "$FP84_SHA" ] && [ "$_rec" != "$FP85_SHA" ] && [ "$_rec" != "$FP86_SHA" ] && [ "$_rec" != "$FP87_SHA" ] && [ "$_rec" != "$FP88_SHA" ] && [ "$_rec" != "$FP89_SHA" ] && [ "$_rec" != "$FP90_SHA" ] && [ "$_rec" != "$FP91_SHA" ]; then fail "SHAFILE_HASH_UNEXPECTED $SHAFILE"; fi
  echo "$_rec  $BAK" | sha256sum -c - >/dev/null || fail "BACKUP_SHA_MISMATCH $BAK"

  STAGE_NEW=$(mktemp "$FP80_DIR/.gf3626-qtee-worker.restore.fp92.XXXXXXXX") || fail STAGE_FAILED
  cp "$BAK" "$STAGE_NEW" || fail STAGE_FAILED
  chmod 755 "$STAGE_NEW" || fail CHMOD_FAILED
  echo "$_rec  $STAGE_NEW" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$STAGE_NEW" "$FP80_WORKER" || fail RENAME_FAILED
  echo "$_rec  $FP80_WORKER" | sha256sum -c - >/dev/null || fail RESTORE_VERIFY_FAILED
  rm -f "$SHAFILE" || fail "RM_FAILED $SHAFILE"
  rm -f "$BAK" || fail "RM_FAILED $BAK"
  echo "RESTORED $FP80_WORKER"
  echo "FP92_RESTORE_REMOVED=1"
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

  WORK=$(mktemp -d "$TMP_BASE/fp92.XXXXXXXX") || fail NO_TMP
  ROOT=$WORK/root
  mkdir "$ROOT" || fail NO_ROOT
  [ "$(readlink -f "$ROOT")" = "$ROOT" ] || fail PATH_ESCAPE

  if _mp=$(denial_mountpoint); then fail "DENIAL_ALREADY_MOUNTED $_mp"; fi
  mount -t ext4 -o rw "$DENIAL_DEV" "$ROOT" || fail MOUNT_FAILED
  MOUNTED=1

  FP80_DIR=$ROOT/usr/lib/bixi/fprint80
  FP80_WORKER=$FP80_DIR/$WORKER_NAME
  BAK=$FP80_WORKER.bak-pre92
  SHAFILE=$BAK.sha256
  FP80_CONF=$ROOT/etc/systemd/system/gf3626-qtee-resident.service.d/80-bixi.conf
  FP81_CONF=$ROOT/etc/systemd/system/fprintd.service.d/81-bixi.conf
  ORIG_WORKER=$ROOT/usr/lib/phonewave-fingerprint/gf3626-qtee-worker

  if [ "$ACTION" = install ]; then do_install; else do_restore; fi

  sync
  umount "$ROOT" || fail "UMOUNT_FAILED $ROOT"
  MOUNTED=0
  if [ "$ACTION" = install ]; then echo "FP92_INSTALL_OK"; else echo "FP92_RESTORE_OK"; fi
}

main "$@"
