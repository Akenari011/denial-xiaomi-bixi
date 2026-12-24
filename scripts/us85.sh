#!/system/bin/sh
# us85.sh - bixi-userspace-85 deniald install / restore (root, bixi, slot _b).
# Usage: us85.sh deniald install|restore
# install: download the userspace-85 deniald, sha256 verify, keep the original in
#   the same dir (deniald.bak-pre85 + deniald.bak-pre85.sha256), atomically
#   replace only /usr/bin/deniald; verify, rollback on failure; sync; umount.
# restore: atomically put the saved original back and verify its stored sha256.
# Private mktemp dir, refuses a pre-existing denial mount; no reboot/slot switch.
set -eu
umask 077
LC_ALL=C
export LC_ALL

TMP_BASE=/data/local/tmp
DENIAL_DEV=/dev/block/by-name/denial
MOUNTS_FILE=/proc/mounts
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-userspace-85
# SHA256 of the bixi-userspace-85 deniald release file.
DENIALD_SHA=898abe665f901423bce09ed5e7b97333744c25ad78c0222f750bba0f3348ec68

WORK=
ROOT=
MOUNTED=0
DEV_REAL=

usage() { echo "usage: us85.sh deniald install|restore" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

cleanup() {
  _st=$?
  set +e
  if [ "$MOUNTED" = 1 ] && [ -n "$ROOT" ]; then
    if umount "$ROOT" 2>/dev/null; then MOUNTED=0; else echo "ERROR: umount $ROOT failed" >&2; _st=1; fi
  fi
  # Never recursive-delete: after a failed umount $ROOT may still be mounted.
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -f "$WORK/$NAME" 2>/dev/null
    if [ "$MOUNTED" = 0 ]; then
      rmdir "$ROOT" 2>/dev/null
      rmdir "$WORK" 2>/dev/null
    fi
  fi
  exit $_st
}

denial_mountpoint() {
  [ -r "$MOUNTS_FILE" ] || fail "UNREADABLE_MOUNTS $MOUNTS_FILE"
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

do_install() {
  SHA=$DENIALD_SHA
  case "$SHA" in *[!0-9a-f]*) fail "SHA_INVALID $NAME" ;; esac
  [ "${#SHA}" -eq 64 ] || fail "SHA_INVALID $NAME"

  check_regular "$T"
  if [ -e "$BAK" ] || [ -L "$BAK" ] || [ -e "$HSH" ] || [ -L "$HSH" ]; then
    fail "BACKUP_EXISTS $BAK"
  fi

  curl -fL "$BASE/$NAME" -o "$WORK/$NAME" || fail DOWNLOAD_FAILED
  echo "$SHA  $WORK/$NAME" | sha256sum -c - >/dev/null || fail DOWNLOAD_SHA_MISMATCH

  ORIG=$(sha256sum "$T" | cut -d' ' -f1)
  case "$ORIG" in *[!0-9a-f]*) fail "BAD_ORIG_HASH" ;; esac
  [ "${#ORIG}" -eq 64 ] || fail "BAD_ORIG_HASH"
  cp -a "$T" "$BAK.tmp.$$" || fail BACKUP_FAILED
  echo "$ORIG  $BAK.tmp.$$" | sha256sum -c - >/dev/null || fail BACKUP_VERIFY_FAILED
  mv "$BAK.tmp.$$" "$BAK" || fail BACKUP_FAILED
  printf '%s\n' "$ORIG" > "$HSH" || fail BACKUP_HASH_WRITE_FAILED

  _stage=$T.us85.new.$$
  cp "$WORK/$NAME" "$_stage" || fail STAGE_FAILED
  chmod 755 "$_stage" || fail CHMOD_FAILED
  echo "$SHA  $_stage" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$_stage" "$T" || fail RENAME_FAILED
  if ! echo "$SHA  $T" | sha256sum -c - >/dev/null; then
    echo "VERIFY_FAILED: rolling back $NAME" >&2
    cp -a "$BAK" "$_stage" || fail ROLLBACK_FAILED
    echo "$ORIG  $_stage" | sha256sum -c - >/dev/null || fail ROLLBACK_VERIFY_FAILED
    mv -f "$_stage" "$T" || fail ROLLBACK_RENAME_FAILED
    echo "$ORIG  $T" | sha256sum -c - >/dev/null || fail ROLLBACK_FAILED
    echo "ROLLED_BACK $NAME ORIG_SHA256=$ORIG" >&2
    exit 1
  fi
  echo "ORIG_SHA256=$ORIG"
  echo "NEW_SHA256=$SHA"
  echo "BACKUP=$BAK"
}

do_restore() {
  check_regular "$BAK"
  [ ! -L "$HSH" ] || fail "SYMLINK $HSH"
  [ -f "$HSH" ] || fail "MISSING_BACKUP_HASH $HSH"
  [ "$(readlink -f "$HSH" 2>/dev/null || true)" = "$HSH" ] || fail "PATH_ESCAPE $HSH"
  _want=$(cat "$HSH" 2>/dev/null || true)
  case "$_want" in *[!0-9a-f]*) fail "BAD_BACKUP_HASH" ;; esac
  [ "${#_want}" -eq 64 ] || fail "BAD_BACKUP_HASH"
  [ "$(sha256sum "$BAK" | cut -d' ' -f1)" = "$_want" ] || fail "BACKUP_HASH_MISMATCH"
  if [ -e "$T" ] || [ -L "$T" ]; then check_regular "$T"; fi
  _stage=$T.us85.restore.$$
  cp -a "$BAK" "$_stage" || fail STAGE_FAILED
  echo "$_want  $_stage" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$_stage" "$T" || fail RENAME_FAILED
  echo "$_want  $T" | sha256sum -c - >/dev/null || fail RESTORE_VERIFY_FAILED
  echo "RESTORED_SHA256=$_want"
}

main() {
  [ "$#" -eq 2 ] || usage
  [ "$1" = deniald ] || usage
  NAME=$1
  ACTION=$2
  case "$ACTION" in install|restore) ;; *) usage ;; esac

  [ "$(id -u)" = 0 ] || fail NOT_ROOT
  [ "$(getprop ro.product.device 2>/dev/null || true)" = bixi ] || fail NOT_BIXI
  [ "$(getprop ro.boot.slot_suffix 2>/dev/null || true)" = _b ] || fail NOT_SLOT_B
  [ -e "$DENIAL_DEV" ] || fail "MISSING_DENIAL_DEV $DENIAL_DEV"
  [ -d "$TMP_BASE" ] || fail "MISSING_TMP_BASE $TMP_BASE"
  DEV_REAL=$(readlink -f "$DENIAL_DEV" 2>/dev/null || true)

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  WORK=$(mktemp -d "$TMP_BASE/us85.XXXXXXXX") || fail NO_TMP
  ROOT=$WORK/root
  mkdir "$ROOT" || fail NO_ROOT
  [ "$(readlink -f "$ROOT")" = "$ROOT" ] || fail PATH_ESCAPE

  if _mp=$(denial_mountpoint); then fail "DENIAL_ALREADY_MOUNTED $_mp"; fi
  mount -t ext4 -o rw "$DENIAL_DEV" "$ROOT" || fail MOUNT_FAILED
  MOUNTED=1

  BIN=$ROOT/usr/bin
  [ -d "$BIN" ] || fail "MISSING $BIN"
  [ "$(readlink -f "$BIN" 2>/dev/null || true)" = "$BIN" ] || fail "PATH_ESCAPE $BIN"
  T=$BIN/$NAME
  BAK=$T.bak-pre85
  HSH=$BAK.sha256

  if [ "$ACTION" = install ]; then do_install; else do_restore; fi

  sync
  umount "$ROOT" || fail "UMOUNT_FAILED $ROOT"
  MOUNTED=0
  if [ "$ACTION" = install ]; then echo "US85_INSTALL_OK $NAME"; else echo "US85_RESTORE_OK $NAME"; fi
}

main "$@"
