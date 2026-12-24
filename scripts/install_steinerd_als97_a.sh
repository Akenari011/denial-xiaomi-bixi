#!/bin/sh
# install_steinerd_als97_a.sh - install/restore steinerd automatic-light fix on Denial A slot (Arch Linux ARM root).
# Usage: install_steinerd_als97_a.sh install|restore
# install: verify TARGET, refuse existing backups, download+sha256 verify the new
#   steinerd, atomically back up TARGET to BAK plus HSH, atomically replace TARGET,
#   then systemctl restart + is-active check; on failure roll back BAK and restart.
# restore: verify BAK and HSH, atomically restore TARGET, delete BAK/HSH, restart.
# Never touches an Android partition. Private mktemp dir; cleanup only removes
# that private directory and its own staging files (find -delete).
set -eu
umask 077
LC_ALL=C
export LC_ALL

BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-steinerd-97
STEINERD_SHA=e57b1b757ee3a71b52160558953681c98e9f7aca4fa239f805a51136f05d6f6e
TARGET=/usr/bin/steinerd
BAK=/usr/bin/steinerd.bak-pre97
HSH=/usr/bin/steinerd.bak-pre97.sha256

WORK=
STAGE=
STAGE_BAK=
STAGE_HSH=
MADE_BAK=0
MADE_HSH=0
INSTALLED=0
COMMITTED=0

usage() { echo "usage: install_steinerd_als97_a.sh install|restore" >&2; exit 2; }
fail() { echo "ABORT: $*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "MISSING_COMMAND $1"
}

remove_tree() {
  _rt=$1
  [ -n "$_rt" ] || return 1
  if [ ! -e "$_rt" ] && [ ! -L "$_rt" ]; then return 0; fi
  case "$_rt" in
    /tmp/steinerd-als.*) ;;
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
  if [ "$_st" -ne 0 ] && [ "$COMMITTED" = 0 ]; then
    if [ "$INSTALLED" = 1 ] && [ -f "$BAK" ]; then
      _rb=$(mktemp "$TARGET.rollback.XXXXXXXX") 2>/dev/null
      if [ -n "$_rb" ] && cp -a "$BAK" "$_rb" 2>/dev/null; then
        chmod 755 "$_rb" 2>/dev/null
        mv -f "$_rb" "$TARGET" 2>/dev/null
      fi
      systemctl restart steinerd.service 2>/dev/null || true
    fi
    if [ -n "$STAGE" ]; then rm -f -- "$STAGE" 2>/dev/null; fi
    if [ -n "$STAGE_BAK" ]; then rm -f -- "$STAGE_BAK" 2>/dev/null; fi
    if [ -n "$STAGE_HSH" ]; then rm -f -- "$STAGE_HSH" 2>/dev/null; fi
    if [ "$MADE_BAK" = 1 ]; then rm -f -- "$BAK" 2>/dev/null; fi
    if [ "$MADE_HSH" = 1 ]; then rm -f -- "$HSH" 2>/dev/null; fi
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then remove_tree "$WORK" 2>/dev/null; fi
  exit $_st
}

valid_sha() {
  case "$1" in *[!0-9a-f]*) fail "SHA_INVALID $2" ;; esac
  [ "${#1}" -eq 64 ] || fail "SHA_INVALID $2"
}

check_regular() {
  [ ! -L "$1" ] || fail "SYMLINK $1"
  [ -f "$1" ] || fail "MISSING $1"
  [ "$(readlink -f "$1" 2>/dev/null || true)" = "$1" ] || fail "PATH_ESCAPE $1"
}

do_install() {
  valid_sha "$STEINERD_SHA" STEINERD_SHA
  check_regular "$TARGET"
  if [ -e "$BAK" ] || [ -L "$BAK" ] || [ -e "$HSH" ] || [ -L "$HSH" ]; then
    fail "BACKUP_EXISTS $BAK (run restore first)"
  fi

  curl -fL "$BASE/steinerd" -o "$WORK/steinerd" || fail DOWNLOAD_FAILED
  echo "$STEINERD_SHA  $WORK/steinerd" | sha256sum -c - >/dev/null || fail DOWNLOAD_SHA_MISMATCH

  ORIG=$(sha256sum "$TARGET" | cut -d' ' -f1)
  valid_sha "$ORIG" ORIG

  STAGE_BAK=$(mktemp "$TARGET.bak-pre97.new.XXXXXXXX") || fail STAGE_FAILED
  cp -a "$TARGET" "$STAGE_BAK" || fail BACKUP_FAILED
  chmod 755 "$STAGE_BAK" || fail CHMOD_FAILED
  echo "$ORIG  $STAGE_BAK" | sha256sum -c - >/dev/null || fail BACKUP_VERIFY_FAILED
  mv -f "$STAGE_BAK" "$BAK" || fail BACKUP_FAILED
  STAGE_BAK=
  MADE_BAK=1

  STAGE_HSH=$(mktemp "$HSH.new.XXXXXXXX") || fail STAGE_FAILED
  printf '%s\n' "$ORIG" > "$STAGE_HSH" || fail BACKUP_HASH_WRITE_FAILED
  chmod 644 "$STAGE_HSH" || fail CHMOD_FAILED
  mv -f "$STAGE_HSH" "$HSH" || fail BACKUP_HASH_WRITE_FAILED
  STAGE_HSH=
  MADE_HSH=1

  STAGE=$(mktemp "$TARGET.new.XXXXXXXX") || fail STAGE_FAILED
  cp "$WORK/steinerd" "$STAGE" || fail STAGE_FAILED
  chmod 755 "$STAGE" || fail CHMOD_FAILED
  echo "$STEINERD_SHA  $STAGE" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$STAGE" "$TARGET" || fail RENAME_FAILED
  STAGE=
  INSTALLED=1
  echo "$STEINERD_SHA  $TARGET" | sha256sum -c - >/dev/null || fail VERIFY_FAILED

  if systemctl restart steinerd.service && systemctl is-active --quiet steinerd.service; then
    :
  else
    fail SYSTEMCTL_RESTART_CHECK_FAILED
  fi

  COMMITTED=1
  echo "ORIG_SHA256=$ORIG"
  echo "STEINERD_SHA256=$STEINERD_SHA"
  echo "STEINERD97_INSTALL_OK"
}

do_restore() {
  check_regular "$BAK"
  [ ! -L "$HSH" ] || fail "SYMLINK $HSH"
  [ -f "$HSH" ] || fail "MISSING_BACKUP_HASH $HSH"
  [ "$(readlink -f "$HSH" 2>/dev/null || true)" = "$HSH" ] || fail "PATH_ESCAPE $HSH"
  _want=$(cat "$HSH" 2>/dev/null || true)
  valid_sha "$_want" HSH
  [ "$(sha256sum "$BAK" | cut -d' ' -f1)" = "$_want" ] || fail "BACKUP_HASH_MISMATCH"

  STAGE=$(mktemp "$TARGET.restore.XXXXXXXX") || fail STAGE_FAILED
  cp -a "$BAK" "$STAGE" || fail STAGE_FAILED
  chmod 755 "$STAGE" || fail CHMOD_FAILED
  echo "$_want  $STAGE" | sha256sum -c - >/dev/null || fail STAGE_SHA_MISMATCH
  mv -f "$STAGE" "$TARGET" || fail RENAME_FAILED
  STAGE=
  echo "$_want  $TARGET" | sha256sum -c - >/dev/null || fail RESTORE_VERIFY_FAILED
  rm -f "$HSH" || fail "RM_FAILED $HSH"
  rm -f "$BAK" || fail "RM_FAILED $BAK"
  systemctl restart steinerd.service || fail SYSTEMCTL_RESTART_FAILED
  echo "RESTORED_SHA256=$_want"
  echo "STEINERD97_RESTORE_OK"
}

main() {
  [ "$#" -eq 1 ] || usage
  ACTION=$1
  case "$ACTION" in install|restore) ;; *) usage ;; esac

  [ "$(id -u)" = 0 ] || fail NOT_ROOT
  need_cmd systemctl
  need_cmd curl
  need_cmd sha256sum

  WORK=$(mktemp -d /tmp/steinerd-als.XXXXXXXX) || fail NO_TMP
  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  if [ "$ACTION" = install ]; then do_install; else do_restore; fi
}

main "$@"
