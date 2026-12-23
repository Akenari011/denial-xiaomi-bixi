#!/system/bin/sh
# fingerprint-diag.sh - bixi fingerprint journal diagnostic (read-only, redacted).
#
# Runs as root on the bixi stock slot (slot _b). Mounts the Denial rootfs
# (/dev/block/by-name/denial) read-only (ext4 ro,noload) in a private mktemp
# directory and collects only the last two boots (-b 0 and -b -1) of the
# fprintd and gf3626-qtee-resident systemd units:
#   journalctl -D /var/log/journal -b N -u UNIT -n 250 -o short-monotonic
# No dmesg, no pstore, no live probe. Nothing is written to the rootfs, and
# only the mount created here is ever unmounted.
# Test hooks: FP_DIAG_TMP_BASE, FP_DIAG_DENIAL_DEV, FP_DIAG_MOUNTS_FILE,
# FP_DIAG_OUT, FP_DIAG_JOURNALCTL_TIMEOUT.
set -eu
umask 077
LC_ALL=C
export LC_ALL

TMP_BASE=${FP_DIAG_TMP_BASE:-/data/local/tmp}
DENIAL_DEV=${FP_DIAG_DENIAL_DEV:-/dev/block/by-name/denial}
MOUNTS_FILE=${FP_DIAG_MOUNTS_FILE:-/proc/mounts}
OUT_BASE=${FP_DIAG_OUT:-/sdcard/Download/bixi_fingerprint_diag_$(date +%Y%m%d_%H%M%S).txt}
JC_TIMEOUT=${FP_DIAG_JOURNALCTL_TIMEOUT:-20}
UNITS='fprintd gf3626-qtee-resident'
BOOTS='0 -1'
N_LINES=250
PAT_FP='fprintd|fingerprint|gf3626|qtee|qcomtee|tee[-_]?fp|gfbixi|mitee|stock-firmware|detect_sensor|init_finished|set_active_group|invoke cmd|load gfbixi|QSEEComCompat|systemd|error|fail|timeout|denied|warn|status|started|starting|stopped|stopping|exited|restart|signal|killed|segfault|panic|abort|permission|not found|unable'

ROOT=
WORK=
OUT=
OUT_TMP=
OWN_MOUNT_SIG=
MOUNTED=0
DEV_REAL=

fail() { echo "ABORT: $*" >&2; exit 1; }

line_count() {
  set -- $(wc -l < "$1" 2>/dev/null || echo 0)
  printf '%s\n' "${1:-0}"
}

# --- read-only mount table helpers: never touch mounts we did not create ---
mount_line_for() {
  [ -r "$MOUNTS_FILE" ] || return 1
  while IFS=' ' read -r _ml_src _ml_mp _ml_fstype _ml_opts _ml_rest; do
    if [ "$_ml_mp" = "$1" ]; then
      printf '%s %s %s %s\n' "$_ml_src" "$_ml_mp" "$_ml_fstype" "$_ml_opts"
      return 0
    fi
  done < "$MOUNTS_FILE"
  return 1
}

is_mountpoint() { mount_line_for "$1" >/dev/null 2>&1; }

mount_sig_for() {
  _ms_line=$(mount_line_for "$1") || return 1
  set -- $_ms_line
  printf '%s|%s\n' "$1" "$3"
}

mount_is_ro() {
  _mr_line=$(mount_line_for "$1") || return 1
  set -- $_mr_line
  case ",$4," in *,ro,*) return 0 ;; esac
  return 1
}

denial_mountpoint() {
  [ -r "$MOUNTS_FILE" ] || return 1
  while IFS=' ' read -r _dm_src _dm_mp _dm_fstype _dm_opts _dm_rest; do
    _dm_hit=0
    if [ "$_dm_src" = "$DENIAL_DEV" ]; then _dm_hit=1; fi
    if [ "$_dm_hit" -eq 0 ] && [ -n "$DEV_REAL" ] && [ "$_dm_src" = "$DEV_REAL" ]; then _dm_hit=1; fi
    if [ "$_dm_hit" -eq 0 ]; then
      case "$_dm_src" in
        /dev/*)
          _dm_sr=$(readlink -f "$_dm_src" 2>/dev/null || true)
          if [ -n "$_dm_sr" ] && [ -n "$DEV_REAL" ] && [ "$_dm_sr" = "$DEV_REAL" ]; then _dm_hit=1; fi
          ;;
      esac
    fi
    if [ "$_dm_hit" -eq 1 ]; then printf '%s\n' "$_dm_mp"; return 0; fi
  done < "$MOUNTS_FILE"
  return 1
}

# redact() inlined verbatim from dm.sh (single file; no eval, no local read).
redact() {
  sed -E \
    -e 's/([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}/[REDACTED-MAC]/g' \
    -e 's/\+[0-9]{8,15}/[REDACTED-PHONE]/g' \
    -e 's/(^|[^A-Za-z0-9_])(own number|phone( number)?|msisdn|tel)[=: ]+\+?[0-9][0-9 ().+-]{5,}[0-9]/\1[REDACTED-PHONE]/gI' \
    -e 's/(^|[^A-Za-z0-9_])(imei|meid|imsi|iccid|msisdn|serial([ _-]?(no|number))?|android_id)[=: ]+("[^"]*"|\[[0-9]+([[:space:],.-][0-9]+)+\]|[0-9]+([[:space:],.-][0-9]+)+|[^ ,;]+)/\1[REDACTED-ID]/gI' \
    -e 's/(^|[^A-Za-z0-9_])(password|passwd|passphrase|psk|wpa[ _-]?psk|wifi[ _-]?psk|secret|token|api[_-]?key|auth[_-]?key|private[_-]?key|wifi[ _-]?pass(phrase)?)[=: ]+("[^"]*"|[^ ,;]+)/\1[REDACTED-SECRET]/gI' \
    -e 's/(^|[^A-Za-z0-9_])(wifi[ _-]?)?ssid[=: ]+("[^"]*"|[^ ,;]+)/\1[REDACTED-SSID]/gI' \
    -e 's/[0-9]{11,}/[REDACTED-ID]/g' \
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/[REDACTED-IP]/g' \
    -e 's/([0-9A-Fa-f]{1,4}:){4,}[0-9A-Fa-f]{0,4}/[REDACTED-IP]/g' \
    -e 's/([0-9A-Fa-f]{1,4}:)*[0-9A-Fa-f]{2,4}::([0-9A-Fa-f]{0,4}:){0,6}[0-9A-Fa-f]{0,4}/[REDACTED-IP]/g' \
    -e 's/[0-9A-Fa-f]{32}/[REDACTED-ID]/g'
}

cleanup() {
  _cl_st=$?
  _cl_fail=0
  set +e
  if [ "$MOUNTED" = 1 ] && [ -n "$ROOT" ] && is_mountpoint "$ROOT"; then
    _cl_cur=$(mount_sig_for "$ROOT" 2>/dev/null || true)
    if [ -n "$OWN_MOUNT_SIG" ] && [ "$_cl_cur" != "$OWN_MOUNT_SIG" ]; then
      echo "WARN: $ROOT is now a different mount (not ours); leaving it" >&2
      _cl_fail=1
    else
      umount "$ROOT" 2>/dev/null
      if is_mountpoint "$ROOT"; then
        sleep 1
        umount "$ROOT" 2>/dev/null
      fi
      if is_mountpoint "$ROOT"; then
        echo "ERROR: own mount still present after umount: $ROOT" >&2
        _cl_fail=1
      fi
    fi
  fi
  if [ -n "$OUT_TMP" ]; then rm -f "$OUT_TMP" 2>/dev/null; fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -f "$WORK"/* 2>/dev/null
    if [ -n "$ROOT" ] && [ -d "$ROOT" ]; then rmdir "$ROOT" 2>/dev/null; fi
    rmdir "$WORK" 2>/dev/null
  fi
  if [ "$_cl_fail" -ne 0 ] && [ "$_cl_st" -eq 0 ]; then _cl_st=1; fi
  exit $_cl_st
}

main() {
  echo "[fpdiag] 1/6 guard: root + bixi + slot _b"
  [ "$(id -u)" = "0" ] || fail NOT_ROOT
  [ "$(getprop ro.product.device 2>/dev/null || true)" = "bixi" ] || fail NOT_BIXI
  [ "$(getprop ro.boot.slot_suffix 2>/dev/null || true)" = "_b" ] || fail NOT_SLOT_B
  [ -e "$DENIAL_DEV" ] || fail "MISSING_DENIAL_DEV $DENIAL_DEV"
  [ -d "$TMP_BASE" ] || fail "MISSING_TMP_BASE $TMP_BASE"
  DEV_REAL=$(readlink -f "$DENIAL_DEV" 2>/dev/null || true)

  if _mp=$(denial_mountpoint); then fail "DENIAL_ALREADY_MOUNTED $_mp"; fi

  trap cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  trap 'exit 129' HUP

  echo "[fpdiag] 2/6 private work dir + mount point under $TMP_BASE"
  WORK=$(mktemp -d "$TMP_BASE/fpdiag.XXXXXXXX") || fail "NO_PRIVATE_DIR $TMP_BASE"
  chmod 700 "$WORK" 2>/dev/null || true
  ROOT=$WORK/root
  mkdir "$ROOT" || fail "NO_PRIVATE_ROOT $ROOT"
  [ "$(readlink -f "$ROOT" 2>/dev/null || true)" = "$ROOT" ] || fail "PATH_ESCAPE $ROOT"
  if is_mountpoint "$ROOT"; then fail "ROOT_ALREADY_MOUNTED $ROOT"; fi

  echo "[fpdiag] 3/6 mount $DENIAL_DEV -> $ROOT (ext4 ro,noload)"
  if ! mount -t ext4 -o ro,noload "$DENIAL_DEV" "$ROOT"; then fail "MOUNT_FAILED $DENIAL_DEV $ROOT"; fi
  MOUNTED=1
  OWN_MOUNT_SIG=$(mount_sig_for "$ROOT" 2>/dev/null || true)
  if ! mount_is_ro "$ROOT"; then fail "NOT_RO $ROOT"; fi
  [ -x "$ROOT/usr/bin/journalctl" ] || fail "NO_JOURNALCTL $ROOT/usr/bin/journalctl"

  echo "[fpdiag] 4/6 collect journal: -b 0/-1, units fprintd/gf3626-qtee-resident, -n 250 -o short-monotonic"
  for _boot in $BOOTS; do
    for _unit in $UNITS; do
      _raw=$WORK/j-b${_boot}-${_unit}.raw
      _err=$WORK/j-b${_boot}-${_unit}.err
      _st=0
      timeout "$JC_TIMEOUT" chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal -b "$_boot" -u "$_unit" -n "$N_LINES" -o short-monotonic --no-pager > "$_raw" 2> "$_err" || _st=$?
      echo "$_st" > "$WORK/j-b${_boot}-${_unit}.status"
      grep -iE "$PAT_FP" "$_raw" > "$WORK/j-b${_boot}-${_unit}.match" 2>/dev/null || true
      echo "[fpdiag]   -b $_boot -u $_unit: journalctl_status=$_st raw_lines=$(line_count "$_raw") matched_lines=$(line_count "$WORK/j-b${_boot}-${_unit}.match")"
    done
  done

  echo "[fpdiag] 5/6 build and redact report"
  {
    echo "=== bixi fingerprint diagnostic (read-only, redacted) ==="
    echo "date_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"
    echo "device=bixi slot=_b"
    echo "scope=journalctl -D /var/log/journal; boots: -b 0 -b -1; units: fprintd gf3626-qtee-resident; -n 250 -o short-monotonic"
    echo "read_only=ext4 ro,noload; no dmesg; no pstore; no probe"
    echo "redaction=[REDACTED-*] applied"
    echo
    echo "=== summary ==="
    for _boot in $BOOTS; do
      for _unit in $UNITS; do
        echo "journal_boot${_boot}_${_unit}_status=$(cat "$WORK/j-b${_boot}-${_unit}.status" 2>/dev/null || echo '?')"
        echo "journal_boot${_boot}_${_unit}_raw_lines=$(line_count "$WORK/j-b${_boot}-${_unit}.raw")"
        echo "journal_boot${_boot}_${_unit}_matched_lines=$(line_count "$WORK/j-b${_boot}-${_unit}.match")"
      done
    done
    echo
    for _boot in $BOOTS; do
      for _unit in $UNITS; do
        echo "=== journal -b $_boot -u $_unit (status=$(cat "$WORK/j-b${_boot}-${_unit}.status" 2>/dev/null || echo '?'), matched=$(line_count "$WORK/j-b${_boot}-${_unit}.match")) ==="
        if [ -s "$WORK/j-b${_boot}-${_unit}.match" ]; then
          cat "$WORK/j-b${_boot}-${_unit}.match"
        else
          echo "(no matched lines)"
        fi
        echo
        echo "=== journalctl stderr -b $_boot -u $_unit (lines=$(line_count "$WORK/j-b${_boot}-${_unit}.err")) ==="
        cat "$WORK/j-b${_boot}-${_unit}.err"
        echo
      done
    done
    echo "=== end ==="
  } > "$WORK/report.raw"

  if ! redact < "$WORK/report.raw" > "$WORK/report.red" 2>/dev/null; then fail REDACT_FAILED; fi

  echo "[fpdiag] 6/6 write new report file"
  _out_dir=${OUT_BASE%/*}
  if [ "$_out_dir" = "$OUT_BASE" ]; then _out_dir=.; fi
  mkdir -p "$_out_dir" 2>/dev/null || fail "NO_OUT_DIR $_out_dir"
  OUT=$OUT_BASE
  _oi=0
  while [ -e "$OUT" ] || [ -L "$OUT" ]; do
    _oi=$((_oi + 1))
    [ "$_oi" -le 100 ] || fail "OUT_EXISTS $OUT_BASE"
    OUT="$OUT_BASE.$_oi"
  done
  OUT_TMP=$OUT.tmp.$$
  if ! cat "$WORK/report.red" > "$OUT_TMP" 2>/dev/null; then fail "OUT_WRITE_FAILED $OUT_TMP"; fi
  if ! ( set -C; cat "$OUT_TMP" > "$OUT" ) 2>/dev/null; then fail "OUT_CREATE_FAILED $OUT"; fi
  rm -f "$OUT_TMP" 2>/dev/null || true
  OUT_TMP=
  echo "PATH=$OUT"
  echo "WROTE $OUT"
}

main "$@"
