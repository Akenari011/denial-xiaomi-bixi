#!/system/bin/sh
# K72 -> K77-rust (CONFIG_RUST=y + sc8541_charger_rs + xiaomi_mca_chg v3 PPS).
# Keeps the existing EROFS tail byte-for-byte; backs up boot_a before writing.
set -eu
umask 077
BOOT=/dev/block/by-name/boot_a
SIZE=100663296
BASE=https://github.com/Akenari011/denial-xiaomi-bixi/releases/download
OLD=586bf0a780b45c7d3936b76797351416f9bb26fb23978340963d437e34483a84
OLD_KSIZE=42867200
NEW=cd3cc4603a8bfcb3d3b30682c236cd339e384ce76918099506af2f5d0557721c
NEW_KSIZE=44046848
TOOL=872dc56cdfcc6a066648e88d90092390814d8b158f7b97dfe2d1293427777817
fail() { echo "ABORT: $*" >&2; exit 1; }
digest() { line=$(sha256sum "$1") || exit 1; echo "${line%% *}"; }
verify() { [ "$(digest "$1")" = "$2" ] || fail "SHA256 mismatch: $1"; }
size() { [ "$(wc -c < "$1")" -eq "$2" ] || fail "bad size: $1"; }
guard() {
  [ "$(id -u)" = 0 ] || fail NOT_ROOT
  [ "$(getprop ro.product.device)" = bixi ] || fail NOT_BIXI
  [ "$(getprop ro.boot.slot_suffix)" = _b ] || fail NOT_SLOT_B
  [ -b "$BOOT" ] && [ "$(blockdev --getsize64 "$BOOT")" = "$SIZE" ] || fail BAD_BOOT_A
}
# Read the low 32 bits of a bounded AVB big-endian offset.
offset() {
  bytes=$(od -An -tu1 -j "$2" -N 8 "$1") || exit 1
  set -- $bytes
  [ "$#" = 8 ] && [ "$1$2$3$4" = 0000 ] || exit 1
  echo $((($5 * 65536 + $6 * 256 + $7) * 256 + $8))
}
check_layout() {
  _img=$1; _ksha=$2; _tail=$3; _ksize=$4
  _start=$((1 + (_ksize + 4095) / 4096))
  size "$_img" "$SIZE"
  [ "$(head -c 8 "$_img")" = ANDROID! ] || fail BAD_HEADER
  [ "$(od -An -tu4 -j 8 -N 4 "$_img")" -eq "$_ksize" ] || fail BAD_KERNEL_SIZE
  end=$(offset "$_img" $((SIZE - 64 + 12))) || fail BAD_FOOTER
  [ "$end" = "$(offset "$_img" $((SIZE - 64 + 20)))" ] || fail BAD_AVB_OFFSET
  [ "$end" -gt $((_start * 4096)) ] && [ "$end" -lt "$SIZE" ] && [ $((end % 4096)) = 0 ] || fail BAD_TAIL
  dd if="$_img" of="$W/kernel" bs=4096 skip=1 count=$((_start - 1)) 2>/dev/null
  head -c "$_ksize" "$W/kernel" > "$W/raw"
  verify "$W/raw" "$_ksha"
  dd if="$_img" of="$_tail" bs=4096 skip="$_start" count=$((end / 4096 - _start)) 2>/dev/null
  size "$_tail" $((end - _start * 4096))
  [ "$(od -An -tx1 -j 1024 -N 4 "$_tail" | tr -d '[:space:]')" = e2e1f5e0 ] || fail BAD_EROFS
}
cleanup() {
  if [ "$writing" = 1 ]; then echo "WRITE NOT VERIFIED. Stay in B. Backup: $BK" >&2; fi
  case "${W:-}" in /data/local/tmp/fk77.????????)
    rm -f "$W/old" "$W/new" "$W/kernel" "$W/raw" "$W/tail" "$W/check" "$W/Image" "$W/patch"
    rmdir "$W" 2>/dev/null || true
    ;;
  esac
}
main() {
  guard
  expected=${1:-}
  if [ -n "$expected" ]; then
    [ "${#expected}" = 64 ] || fail BAD_EXPECTED_BOOT_SHA
    verify "$BOOT" "$expected"
  fi
  W=$(mktemp -d /data/local/tmp/fk77.XXXXXXXX) || fail NO_TMP
  writing=0
  trap cleanup EXIT
  trap 'exit 1' HUP INT TERM
  dd if="$BOOT" of="$W/old" bs=1048576 count=96
  if [ -z "$expected" ]; then
    expected=$(digest "$W/old") || fail HASH_FAILED
    [ "${#expected}" = 64 ] || fail HASH_FAILED
  fi
  verify "$W/old" "$expected"
  verify "$BOOT" "$expected"
  check_layout "$W/old" "$OLD" "$W/tail" "$OLD_KSIZE"
  echo K72_AND_TAIL_OK
  curl -fL --retry 2 "$BASE/bixi-kernel-77-rust/Image" -o "$W/Image"
  curl -fL --retry 2 "$BASE/bixi-kernel-60/patch-boot-gki" -o "$W/patch"
  verify "$W/Image" "$NEW"
  verify "$W/patch" "$TOOL"
  chmod 700 "$W/patch"
  "$W/patch" "$W/old" "$W/Image" "$W/new" --tail "$W/tail"
  check_layout "$W/new" "$NEW" "$W/check" "$NEW_KSIZE"
  cmp "$W/tail" "$W/check" || fail TAIL_CHANGED
  target=$(digest "$W/new") || fail HASH_FAILED
  [ "${#target}" = 64 ] || fail HASH_FAILED
  BK=/sdcard/Download/bixi_boot_a_before_kernel77_$(date +%Y%m%d_%H%M%S).img
  (set -C; cat "$W/old" > "$BK") || fail BACKUP_FAILED
  sync
  size "$BK" "$SIZE"
  verify "$BK" "$expected"
  echo "backup=$BK"
  echo "BACKUP_OK $expected"
  guard
  verify "$BOOT" "$expected"
  echo "writing boot_a only; target=$target"
  writing=1
  dd if="$W/new" of="$BOOT" bs=1048576
  sync
  verify "$BOOT" "$target"
  writing=0
  echo "FLASH_OK $target"
}
main "$@"
