#!/system/bin/sh
# fingerprint-diag.sh - bixi fingerprint journal diagnostic (FPDiag79, read-only, redacted).
#
# Runs as root on the bixi stock slot (slot _b). Mounts the Denial rootfs
# (/dev/block/by-name/denial) read-only (ext4 ro,noload) in a private mktemp
# directory, mounts /proc and /sys read-only for chroot journalctl (as
# diag66.sh does), and reads the offline systemd journal with journalctl -D.
# The offline journal has no usable boot index (journalctl boot selectors
# fail with "No journal boot entry found"), so no boot selector is used.
#   primary: journalctl -D /var/log/journal --system --no-pager \
#            -o short-precise -n 300 -u fprintd.service -u gf3626-qtee-resident.service
#   fallback if primary fails or has no valid lines: journalctl -D /var/log/journal
#            --no-pager -o short-precise -n 35000; then a local
#            fprintd/gf3626/fingerprint filter; last 500 lines only.
# Every journalctl call has timeout 20. No dmesg, no pstore, no live probe.
# Nothing is written to the rootfs; only mounts created here are unmounted.
# Test hooks: FP_DIAG_TMP_BASE, FP_DIAG_DENIAL_DEV, FP_DIAG_MOUNTS_FILE,
# FP_DIAG_OUT, FP_DIAG_JOURNALCTL_TIMEOUT.
set -eu
umask 077
LC_ALL=C
export LC_ALL

FP_DIAG_VERSION=FPDiag79
TMP_BASE=${FP_DIAG_TMP_BASE:-/data/local/tmp}
DENIAL_DEV=${FP_DIAG_DENIAL_DEV:-/dev/block/by-name/denial}
MOUNTS_FILE=${FP_DIAG_MOUNTS_FILE:-/proc/mounts}
OUT_BASE=${FP_DIAG_OUT:-/sdcard/Download/bixi_fingerprint_diag_$(date +%Y%m%d_%H%M%S).txt}
JC_TIMEOUT=${FP_DIAG_JOURNALCTL_TIMEOUT:-20}
PRIMARY_N=300
FALLBACK_N=35000
FALLBACK_MAX=500
PAT_FP='fprintd|fingerprint|gf3626|qtee|qcomtee|tee[-_]?fp|gfbixi|mitee|stock-firmware|detect_sensor|init_finished|set_active_group|invoke cmd|load gfbixi|QSEEComCompat'

ROOT=
WORK=
OUT=
OUT_TMP=
OWN_MOUNTS=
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

add_own_mount() {
  _am_sig=$(mount_sig_for "$1" 2>/dev/null || true)
  printf '%s|%s\n' "$1" "$_am_sig" >> "$OWN_MOUNTS"
}

mount_pseudo_ro() {
  _type=$1
  _src=$2
  _dst=$3
  if [ ! -d "$_dst" ]; then
    echo "WARN: $_dst missing in rootfs; skipping $_type mount" >&2
    return 0
  fi
  if is_mountpoint "$_dst"; then
    echo "WARN: $_dst is already a mountpoint; skipping $_type mount" >&2
    return 0
  fi
  if ! mount -t "$_type" -o ro "$_src" "$_dst"; then
    echo "WARN: mount -t $_type -o ro $_dst failed" >&2
    return 0
  fi
  add_own_mount "$_dst"
  if ! mount_is_ro "$_dst"; then
    echo "WARN: $_dst did not mount read-only; unmounting it" >&2
    umount "$_dst" 2>/dev/null || true
  fi
  return 0
}

cleanup() {
  _cl_st=$?
  _cl_fail=0
  set +e
  if [ -n "$OWN_MOUNTS" ] && [ -f "$OWN_MOUNTS" ] && [ -n "$WORK" ] && [ -d "$WORK" ]; then
    _cl_rev=""
    while IFS= read -r _cl_line; do
      _cl_rev="$_cl_line
$_cl_rev"
    done < "$OWN_MOUNTS"
    while IFS='|' read -r _cl_mp _cl_src _cl_fstype; do
      [ -n "$_cl_mp" ] || continue
      is_mountpoint "$_cl_mp" || continue
      _cl_cur=$(mount_sig_for "$_cl_mp" 2>/dev/null || true)
      if [ -n "$_cl_src" ] && [ "$_cl_cur" != "$_cl_src|$_cl_fstype" ]; then
        echo "WARN: $_cl_mp is now a different mount (not ours); leaving it" >&2
        continue
      fi
      if ! umount "$_cl_mp" 2>/dev/null; then
        sleep 1
        if ! umount "$_cl_mp" 2>/dev/null; then
          echo "ERROR: failed to unmount own mount $_cl_mp after retry" >&2
          _cl_fail=1
        fi
      fi
      if is_mountpoint "$_cl_mp"; then
        echo "ERROR: own mount still present after umount: $_cl_mp" >&2
        _cl_fail=1
      fi
    done <<EOF
$_cl_rev
EOF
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
  OWN_MOUNTS=$WORK/ownmounts
  : > "$OWN_MOUNTS"
  mkdir "$ROOT" || fail "NO_PRIVATE_ROOT $ROOT"
  [ "$(readlink -f "$ROOT" 2>/dev/null || true)" = "$ROOT" ] || fail "PATH_ESCAPE $ROOT"
  if is_mountpoint "$ROOT"; then fail "ROOT_ALREADY_MOUNTED $ROOT"; fi

  echo "[fpdiag] 3/6 mount $DENIAL_DEV -> $ROOT (ext4 ro,noload) + ro proc/sysfs"
  if ! mount -t ext4 -o ro,noload "$DENIAL_DEV" "$ROOT"; then fail "MOUNT_FAILED $DENIAL_DEV $ROOT"; fi
  add_own_mount "$ROOT"
  if ! mount_is_ro "$ROOT"; then fail "NOT_RO $ROOT"; fi
  [ -x "$ROOT/usr/bin/journalctl" ] || fail "NO_JOURNALCTL $ROOT/usr/bin/journalctl"
  mount_pseudo_ro proc proc "$ROOT/proc"
  mount_pseudo_ro sysfs sysfs "$ROOT/sys"

  echo "[fpdiag] 4/6 primary journal query: --system -n $PRIMARY_N -u fprintd.service -u gf3626-qtee-resident.service"
  PR_RAW=$WORK/primary.raw
  PR_ERR=$WORK/primary.err
  PR_ST=0
  timeout "$JC_TIMEOUT" chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --system --no-pager -o short-precise -n "$PRIMARY_N" -u fprintd.service -u gf3626-qtee-resident.service > "$PR_RAW" 2> "$PR_ERR" || PR_ST=$?
  grep -iE "$PAT_FP" "$PR_RAW" > "$WORK/primary.match" 2>/dev/null || true
  PR_RAW_N=$(line_count "$PR_RAW")
  PR_MATCH_N=$(line_count "$WORK/primary.match")
  echo "[fpdiag]   primary: journalctl_status=$PR_ST raw_lines=$PR_RAW_N matched_lines=$PR_MATCH_N"

  USED=primary
  FB_RAN=0
  FB_ST=0
  FB_RAW_N=0
  FB_MATCH_N=0
  FB_SHOWN_N=0
  if [ "$PR_ST" -ne 0 ] || [ "$PR_MATCH_N" -eq 0 ]; then
    echo "WARN: primary journal query failed or returned no valid lines (status=$PR_ST matched=$PR_MATCH_N); trying fallback" >&2
    USED=fallback
    FB_RAN=1
    FB_RAW=$WORK/fallback.raw
    FB_ERR=$WORK/fallback.err
    timeout "$JC_TIMEOUT" chroot "$ROOT" /usr/bin/journalctl -D /var/log/journal --no-pager -o short-precise -n "$FALLBACK_N" > "$FB_RAW" 2> "$FB_ERR" || FB_ST=$?
    grep -iE "$PAT_FP" "$FB_RAW" > "$WORK/fallback.match" 2>/dev/null || true
    tail -n "$FALLBACK_MAX" "$WORK/fallback.match" > "$WORK/fallback.shown" 2>/dev/null || true
    FB_RAW_N=$(line_count "$FB_RAW")
    FB_MATCH_N=$(line_count "$WORK/fallback.match")
    FB_SHOWN_N=$(line_count "$WORK/fallback.shown")
    echo "[fpdiag]   fallback: journalctl_status=$FB_ST raw_lines=$FB_RAW_N matched_lines=$FB_MATCH_N shown_lines=$FB_SHOWN_N"
    if [ "$FB_ST" -ne 0 ] || [ "$FB_MATCH_N" -eq 0 ]; then
      echo "WARN: fallback journal query also returned no valid fingerprint lines (status=$FB_ST matched=$FB_MATCH_N)" >&2
      USED=none
    fi
  fi

  echo "[fpdiag] 5/6 build and redact report"
  {
    echo "=== bixi fingerprint diagnostic ($FP_DIAG_VERSION, read-only, redacted) ==="
    echo "date_utc=$(date -u '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || echo unknown)"
    echo "device=bixi slot=_b"
    echo "version=$FP_DIAG_VERSION"
    echo "scope=journalctl -D /var/log/journal; no boot selector; --system --no-pager -o short-precise -n 300 -u fprintd.service -u gf3626-qtee-resident.service"
    echo "fallback=journalctl -D /var/log/journal --no-pager -o short-precise -n 35000; local fprintd/gf3626/fingerprint filter; last 500 lines"
    echo "read_only=ext4 ro,noload; proc/sysfs ro; no dmesg; no pstore; no probe"
    echo "redaction=[REDACTED-*] applied"
    echo
    echo "=== summary ==="
    echo "result=$USED"
    echo "primary_status=$PR_ST"
    echo "primary_raw_lines=$PR_RAW_N"
    echo "primary_matched_lines=$PR_MATCH_N"
    echo "primary_stderr_lines=$(line_count "$PR_ERR")"
    echo "fallback_ran=$FB_RAN"
    echo "fallback_status=$FB_ST"
    echo "fallback_raw_lines=$FB_RAW_N"
    echo "fallback_matched_lines=$FB_MATCH_N"
    echo "fallback_shown_lines=$FB_SHOWN_N"
    echo "fallback_limited=$(if [ "$FB_MATCH_N" -gt "$FB_SHOWN_N" ]; then echo yes; else echo no; fi)"
    echo
    echo "=== primary journal (status=$PR_ST, raw_lines=$PR_RAW_N, matched_lines=$PR_MATCH_N) ==="
    if [ "$PR_MATCH_N" -gt 0 ]; then cat "$WORK/primary.match"; else echo "(no matched lines)"; fi
    echo
    echo "=== primary journalctl stderr (lines=$(line_count "$PR_ERR")) ==="
    cat "$PR_ERR"
    echo
    if [ "$FB_RAN" = 1 ]; then
      echo "=== fallback fingerprint lines (shown=$FB_SHOWN_N matched=$FB_MATCH_N status=$FB_ST) ==="
      if [ "$FB_SHOWN_N" -gt 0 ]; then cat "$WORK/fallback.shown"; else echo "(no matched lines)"; fi
      echo
      echo "=== fallback journalctl stderr (lines=$(line_count "$FB_ERR")) ==="
      cat "$FB_ERR"
      echo
    fi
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
  if [ "$USED" = none ]; then
    echo "WARN: no fingerprint journal lines from any query; diagnostic kept at $OUT" >&2
    echo "WARN: no fingerprint journal lines from any query; diagnostic kept at $OUT"
    exit 2
  fi
  exit 0
}

main "$@"