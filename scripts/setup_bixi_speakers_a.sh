#!/bin/bash
# Runtime CS35L43 speaker DSP firmware naming mapper & read-only calibration copier
# for Xiaomi MIX Flip 2 (bixi, Slot A Linux).
#
# Safety invariants:
# - NEVER writes a single byte to /mnt/vendor/persist, /run/persist, or /run/stock-firmware.
# - NEVER modifies UCM HiFi.conf (operator reviews probe output before removing ASPRX1 bypass).
# - All read-only source and bundle SHA256SUMS checks execute BEFORE creating any target
#   directory, symlink, backup, or file (zero dirty state on validation failure).
# - Automatically backs up every replaced path under a unique mktemp backup directory,
#   rolls back automatically on mid-write failure, and supports explicit --rollback.
set -euo pipefail

MODE="install"
ODM_FW_DIR="/run/stock-firmware/odm/firmware"
CIRRUS_FW_DIR="/usr/lib/firmware/cirrus"
PERSIST_CAL_SRC=""
STATE_DIR="/var/lib/bixi-speakers"
BUNDLE_DIR=""
ROOT_PREFIX=""

usage() {
    cat << 'USAGE'
Usage: setup_bixi_speakers_a.sh [OPTIONS]

Options:
  --install              Install cirrus firmware symlinks, copy crus_calr.bin read-only,
                         and optionally install bixi-speakers units (default)
  --verify-only          Only verify stock firmware, calibration file (0600, 12B non-zero),
                         and firmware symlink targets
  --rollback [BACKUP]    Restore previous backup (defaults to latest backup)
  --bundle-dir DIR       Install bixi-speakers, bixi-speakers.service, 91-bixi-speakers.rules
                         from DIR (strictly requires SHA256SUMS matching all 3 files)
  --odm-fw-dir DIR       Override read-only stock ODM firmware directory
                         (default: /run/stock-firmware/odm/firmware)
  --cal-src PATH         Override read-only source path for crus_calr.bin
  --root-prefix DIR      Optional rootfs prefix for dry-run / staging tests
  -h, --help             Show this help
USAGE
}

ROLLBACK_ARG=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --install) MODE="install"; shift ;;
        --verify-only) MODE="verify"; shift ;;
        --rollback)
            MODE="rollback"
            if [[ $# -gt 1 && "$2" != --* ]]; then
                ROLLBACK_ARG="$2"
                shift 2
            else
                shift
            fi
            ;;
        --bundle-dir) BUNDLE_DIR="$2"; shift 2 ;;
        --odm-fw-dir) ODM_FW_DIR="$2"; shift 2 ;;
        --cal-src) PERSIST_CAL_SRC="$2"; shift 2 ;;
        --root-prefix) ROOT_PREFIX="$2"; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        *) echo "setup_bixi_speakers_a: unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

TARGET_CIRRUS="${ROOT_PREFIX}${CIRRUS_FW_DIR}"
TARGET_STATE="${ROOT_PREFIX}${STATE_DIR}"
TARGET_CAL="${TARGET_STATE}/crus_calr.bin"
BACKUP_ROOT="${TARGET_STATE}/backup"

# Expected cirrus driver names -> stock ODM firmware filenames.
declare -A FW_MAP=(
    ["cs35l43-dsp1-spk-prot-xiaomi-bixi.wmfw"]="cs35l43-dsp1-spk-prot.wmfw"
    ["cs35l43-dsp1-spk-prot-xiaomi-bixi-b.bin"]="B-cs35l43-dsp1-spk-prot.bin"
    ["cs35l43-dsp1-spk-prot-xiaomi-bixi-tf.bin"]="TF-cs35l43-dsp1-spk-prot.bin"
    ["cs35l43-dsp1-spk-prot-xiaomi-bixi-tb.bin"]="TB-cs35l43-dsp1-spk-prot.bin"
)

readonly FW_ORDER=(
    "cs35l43-dsp1-spk-prot-xiaomi-bixi.wmfw"
    "cs35l43-dsp1-spk-prot-xiaomi-bixi-b.bin"
    "cs35l43-dsp1-spk-prot-xiaomi-bixi-tf.bin"
    "cs35l43-dsp1-spk-prot-xiaomi-bixi-tb.bin"
)

readonly BUNDLE_FILES=(
    "bixi-speakers"
    "bixi-speakers.service"
    "91-bixi-speakers.rules"
)

detect_persist_cal() {
    if [[ -n "$PERSIST_CAL_SRC" ]]; then
        echo "$PERSIST_CAL_SRC"
        return 0
    fi
    local cand
    for cand in \
        "/mnt/vendor/persist/audio/crus_calr.bin" \
        "/run/persist/audio/crus_calr.bin"; do
        if [[ ! -L "$cand" && -f "$cand" && -r "$cand" ]]; then
            echo "$cand"
            return 0
        fi
    done
    return 1
}

verify_cal_file() {
    local cal_path="$1"
    local label="$2"
    if [[ -z "$cal_path" || -L "$cal_path" || ! -f "$cal_path" || ! -r "$cal_path" ]]; then
        echo "setup_bixi_speakers_a: invalid or missing $label at '$cal_path' (must be regular non-symlink)" >&2
        return 1
    fi
    local sz hex
    sz=$(stat -c '%s' "$cal_path")
    if [[ "$sz" != "12" ]]; then
        echo "setup_bixi_speakers_a: $label '$cal_path' size is $sz bytes (expected exact 12 bytes for 3 amps)" >&2
        return 1
    fi
    hex=$(od -An -tx1 "$cal_path" | tr -d '[:space:]')
    if [[ "$hex" == "000000000000000000000000" ]]; then
        echo "setup_bixi_speakers_a: $label '$cal_path' is all-zero (refusing uncalibrated data)" >&2
        return 1
    fi
    return 0
}

backup_path() {
    local bdir="$1"
    local abs="$2"
    local rel="${abs#/}"
    if [[ -L "$abs" ]]; then
        local target
        target=$(readlink "$abs")
        printf "SYMLINK\t%s\t%s\n" "$abs" "$target" >> "$bdir/manifest.tsv"
    elif [[ -e "$abs" ]]; then
        mkdir -p "$bdir/files/$(dirname "$rel")"
        cp -a "$abs" "$bdir/files/$rel"
        printf "FILE\t%s\t%s\n" "$abs" "$rel" >> "$bdir/manifest.tsv"
    else
        printf "ABSENT\t%s\t-\n" "$abs" >> "$bdir/manifest.tsv"
    fi
}

do_rollback() {
    local bdir="${1:-$ROLLBACK_ARG}"
    if [[ -z "$bdir" ]]; then
        if [[ ! -L "$BACKUP_ROOT/latest" ]]; then
            echo "setup_bixi_speakers_a: no backup found under $BACKUP_ROOT" >&2
            exit 1
        fi
        bdir="$(readlink -f "$BACKUP_ROOT/latest")"
    fi
    if [[ ! -f "$bdir/manifest.tsv" ]]; then
        echo "setup_bixi_speakers_a: invalid backup manifest at $bdir/manifest.tsv" >&2
        exit 1
    fi
    echo "Rolling back from $bdir ..."
    if [[ -s "$bdir/manifest.tsv" ]]; then
        tac "$bdir/manifest.tsv" | while IFS=$'\t' read -r kind abs extra; do
            case "$kind" in
                ABSENT)
                    rm -f "$abs"
                    echo "  removed added path: $abs"
                    ;;
                SYMLINK)
                    mkdir -p "$(dirname "$abs")"
                    ln -sfn "$extra" "$abs"
                    echo "  restored symlink: $abs -> $extra"
                    ;;
                FILE)
                    mkdir -p "$(dirname "$abs")"
                    rm -f "$abs"
                    cp -a --remove-destination "$bdir/files/$extra" "$abs"
                    echo "  restored file: $abs"
                    ;;
                *)
                    echo "setup_bixi_speakers_a: unknown manifest entry '$kind'" >&2
                    exit 1
                    ;;
            esac
        done
    fi
    echo "Rollback complete."
}

normalize_odm_dir() {
    if [[ ! -d "$ODM_FW_DIR" ]]; then
        echo "setup_bixi_speakers_a: stock ODM firmware directory not found: $ODM_FW_DIR" >&2
        exit 1
    fi
    ODM_FW_DIR="$(readlink -f "$ODM_FW_DIR")"
}

verify_stock_fw() {
    local dst src_name src_path
    for dst in "${FW_ORDER[@]}"; do
        src_name="${FW_MAP[$dst]}"
        src_path="${ODM_FW_DIR}/${src_name}"
        if [[ ! -f "$src_path" || ! -r "$src_path" || ! -s "$src_path" ]]; then
            echo "setup_bixi_speakers_a: missing or unreadable stock firmware $src_path" >&2
            exit 1
        fi
    done
}

verify_bundle_strict() {
    local f sums_file matched line_count uniq_count
    if [[ ! -d "$BUNDLE_DIR" ]]; then
        echo "setup_bixi_speakers_a: bundle directory not found: $BUNDLE_DIR" >&2
        exit 1
    fi
    sums_file="$BUNDLE_DIR/SHA256SUMS"
    if [[ -L "$sums_file" || ! -f "$sums_file" || ! -r "$sums_file" ]]; then
        echo "setup_bixi_speakers_a: required regular file $sums_file missing or unreadable" >&2
        exit 1
    fi
    for f in "${BUNDLE_FILES[@]}"; do
        if [[ -L "$BUNDLE_DIR/$f" || ! -f "$BUNDLE_DIR/$f" || ! -r "$BUNDLE_DIR/$f" || ! -s "$BUNDLE_DIR/$f" ]]; then
            echo "setup_bixi_speakers_a: missing or invalid bundle file $BUNDLE_DIR/$f" >&2
            exit 1
        fi
    done
    matched=$(grep -E '^[0-9a-fA-F]{64} [ *](bixi-speakers|bixi-speakers\.service|91-bixi-speakers\.rules)$' "$sums_file" || true)
    if [[ -z "$matched" ]]; then
        echo "setup_bixi_speakers_a: no valid bundle entries found in $sums_file" >&2
        exit 1
    fi
    line_count=$(printf '%s\n' "$matched" | wc -l | tr -d '[:space:]')
    uniq_count=$(printf '%s\n' "$matched" | awk '{f=$2; sub(/^\*/, "", f); print f}' | sort -u | wc -l | tr -d '[:space:]')
    if [[ "$line_count" != "3" || "$uniq_count" != "3" ]]; then
        echo "setup_bixi_speakers_a: $sums_file must contain exactly 3 distinct entries for bixi-speakers, bixi-speakers.service, 91-bixi-speakers.rules (got lines=$line_count unique=$uniq_count)" >&2
        exit 1
    fi
    echo "[VERIFY] Checking strict SHA256SUMS (3/3 entries) in $BUNDLE_DIR ..."
    (
        cd "$BUNDLE_DIR"
        printf '%s\n' "$matched" | sha256sum -c -
    )
}

do_verify() {
    normalize_odm_dir
    verify_stock_fw
    echo "[OK] Stock ODM CS35L43 firmware files verified in $ODM_FW_DIR"
    local dst link_path expected_real actual_real
    for dst in "${FW_ORDER[@]}"; do
        link_path="${TARGET_CIRRUS}/${dst}"
        expected_real="$(readlink -f "${ODM_FW_DIR}/${FW_MAP[$dst]}")"
        if [[ ! -L "$link_path" ]]; then
            echo "setup_bixi_speakers_a: expected firmware symlink at $link_path" >&2
            exit 1
        fi
        actual_real="$(readlink -f "$link_path" || true)"
        if [[ -z "$actual_real" || "$actual_real" != "$expected_real" || ! -f "$actual_real" || ! -r "$actual_real" || ! -s "$actual_real" ]]; then
            echo "setup_bixi_speakers_a: firmware symlink $link_path resolves to '$actual_real' (expected '$expected_real')" >&2
            exit 1
        fi
        sha256sum "$link_path"
    done
    verify_cal_file "$TARGET_CAL" "private calibration"
    local cal_mode
    cal_mode=$(stat -c '%a' "$TARGET_CAL")
    if [[ "$cal_mode" != "600" ]]; then
        echo "setup_bixi_speakers_a: unexpected calibration mode $cal_mode on $TARGET_CAL (expected 600)" >&2
        exit 1
    fi
    echo "[OK] Private calibration copy verified (12 bytes, non-zero, mode 0600):"
    sha256sum "$TARGET_CAL"
}

if [[ "$MODE" == "rollback" ]]; then
    do_rollback
    exit 0
fi

if [[ "$MODE" == "verify" ]]; then
    do_verify
    exit 0
fi

# --- Install mode: ALL read-only preflight checks run BEFORE touching target root ---
normalize_odm_dir
verify_stock_fw

CAL_SRC="$(detect_persist_cal || true)"
verify_cal_file "$CAL_SRC" "read-only crus_calr.bin"

if [[ -n "$BUNDLE_DIR" ]]; then
    verify_bundle_strict
fi

# --- Write phase with automatic ERR rollback protection ---
INSTALL_ACTIVE=0
BDIR=""
on_install_err() {
    local rc=$?
    local line="$1"
    trap - ERR
    echo "setup_bixi_speakers_a: write phase failed at line $line (rc=$rc)" >&2
    if [[ "$INSTALL_ACTIVE" == "1" && -n "$BDIR" && -f "$BDIR/manifest.tsv" ]]; then
        echo "setup_bixi_speakers_a: automatically rolling back partial changes from $BDIR ..." >&2
        do_rollback "$BDIR" >&2 || echo "setup_bixi_speakers_a: WARNING: automatic rollback encountered an error; inspect $BDIR" >&2
    fi
    exit "$rc"
}

TS="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p "$TARGET_STATE" "$BACKUP_ROOT" "$TARGET_CIRRUS"
chmod 0700 "$TARGET_STATE"
BDIR="$(mktemp -d "${BACKUP_ROOT}/${TS}.XXXXXX")"
: > "$BDIR/manifest.tsv"

INSTALL_ACTIVE=1
trap 'on_install_err $LINENO' ERR

# 1. Create cirrus firmware naming symlinks (never copying proprietary binaries into Git).
for dst in "${FW_ORDER[@]}"; do
    src_path="${ODM_FW_DIR}/${FW_MAP[$dst]}"
    link_path="${TARGET_CIRRUS}/${dst}"
    backup_path "$BDIR" "$link_path"
    rm -f "$link_path"
    ln -s "$src_path" "$link_path"
    echo "[LINK] $link_path -> $src_path"
done

# 2. Read-only copy of crus_calr.bin into private 0600 storage (zero writes to persist!).
backup_path "$BDIR" "$TARGET_CAL"
tmp_cal="${TARGET_STATE}/.crus_calr.bin.tmp.$$"
rm -f "$tmp_cal"
install -m 0600 "$CAL_SRC" "$tmp_cal"
if [[ "$(id -u)" == "0" ]]; then
    chown root:root "$TARGET_STATE" "$tmp_cal"
fi
mv -f "$tmp_cal" "$TARGET_CAL"
echo "[CAL] Read-only copied $CAL_SRC -> $TARGET_CAL (0600)"
sha256sum "$TARGET_CAL"

# 3. Optionally install verified bixi-speakers service + udev rule from bundle directory.
if [[ -n "$BUNDLE_DIR" ]]; then
    declare -A UNIT_MAP=(
        ["bixi-speakers"]="${ROOT_PREFIX}/usr/lib/phonewave/bixi-speakers:0755"
        ["bixi-speakers.service"]="${ROOT_PREFIX}/usr/lib/systemd/system/bixi-speakers.service:0644"
        ["91-bixi-speakers.rules"]="${ROOT_PREFIX}/usr/lib/udev/rules.d/91-bixi-speakers.rules:0644"
    )
    for f in "${BUNDLE_FILES[@]}"; do
        spec="${UNIT_MAP[$f]}"
        dst="${spec%:*}"
        mode="${spec##*:}"
        mkdir -p "$(dirname "$dst")"
        backup_path "$BDIR" "$dst"
        install -m "$mode" "$BUNDLE_DIR/$f" "$dst"
        if [[ "$(id -u)" == "0" ]]; then
            chown root:root "$dst"
        fi
        echo "[INSTALL] $dst ($mode)"
        sha256sum "$dst"
    done
fi

ln -sfn "$BDIR" "$BACKUP_ROOT/latest"
INSTALL_ACTIVE=0
trap - ERR

echo "[DONE] Backup recorded at: $BDIR"
echo "       Rollback command:   $0 --rollback $BDIR"
echo "       Note: HiFi.conf was intentionally NOT modified; verify crus_calr.bin slot order"
echo "             and mixer_paths_sun_mtp.xml before removing ASPRX1 bypass in HiFi.conf."
