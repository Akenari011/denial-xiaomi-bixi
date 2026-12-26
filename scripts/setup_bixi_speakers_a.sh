#!/bin/bash
# Runtime CS35L43 speaker DSP firmware naming mapper & read-only calibration copier
# for Xiaomi MIX Flip 2 (bixi, Slot A Linux).
#
# Safety invariants:
# - NEVER writes a single byte to /mnt/vendor/persist, /run/persist, or /run/stock-firmware.
# - NEVER modifies UCM HiFi.conf (operator reviews probe output before removing ASPRX1 bypass).
# - Automatically backs up any replaced target files and supports full --rollback.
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
  --verify-only          Only verify stock firmware, calibration file, and symlinks
  --rollback [BACKUP]    Restore previous backup (defaults to latest backup)
  --bundle-dir DIR       Install bixi-speakers, bixi-speakers.service, 91-bixi-speakers.rules
                         from DIR (verifies SHA256SUMS if present)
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
    local bdir="$ROLLBACK_ARG"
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
    # Restore in reverse order of recording.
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
                cp -a "$bdir/files/$extra" "$abs"
                echo "  restored file: $abs"
                ;;
            *)
                echo "setup_bixi_speakers_a: unknown manifest entry '$kind'" >&2
                exit 1
                ;;
        esac
    done
    echo "Rollback complete."
}

verify_stock_fw() {
    local dst src_name src_path
    for dst in "${!FW_MAP[@]}"; do
        src_name="${FW_MAP[$dst]}"
        src_path="${ODM_FW_DIR}/${src_name}"
        if [[ ! -f "$src_path" || ! -r "$src_path" || ! -s "$src_path" ]]; then
            echo "setup_bixi_speakers_a: missing or unreadable stock firmware $src_path" >&2
            exit 1
        fi
    done
}

do_verify() {
    verify_stock_fw
    echo "[OK] Stock ODM CS35L43 firmware files verified in $ODM_FW_DIR"
    local dst link_path
    for dst in "${!FW_MAP[@]}"; do
        link_path="${TARGET_CIRRUS}/${dst}"
        if [[ ! -f "$link_path" || ! -r "$link_path" ]]; then
            echo "setup_bixi_speakers_a: missing target firmware link $link_path" >&2
            exit 1
        fi
        sha256sum "$link_path"
    done
    if [[ -L "$TARGET_CAL" || ! -f "$TARGET_CAL" || ! -r "$TARGET_CAL" ]]; then
        echo "setup_bixi_speakers_a: invalid or missing private calibration $TARGET_CAL" >&2
        exit 1
    fi
    local sz
    sz=$(stat -c '%s' "$TARGET_CAL")
    if [[ "$sz" != "12" ]]; then
        echo "setup_bixi_speakers_a: unexpected calibration size $sz (expected 12)" >&2
        exit 1
    fi
    echo "[OK] Private calibration copy verified ($sz bytes):"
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

# --- Install mode ---
verify_stock_fw

CAL_SRC="$(detect_persist_cal || true)"
if [[ -z "$CAL_SRC" || -L "$CAL_SRC" || ! -f "$CAL_SRC" || ! -r "$CAL_SRC" ]]; then
    echo "setup_bixi_speakers_a: read-only crus_calr.bin not found (checked /mnt/vendor/persist/audio/crus_calr.bin and /run/persist/audio/crus_calr.bin)" >&2
    exit 1
fi
CAL_SIZE="$(stat -c '%s' "$CAL_SRC")"
if [[ "$CAL_SIZE" != "12" ]]; then
    echo "setup_bixi_speakers_a: source $CAL_SRC size is $CAL_SIZE bytes (expected exact 12 bytes for 3 amps)" >&2
    exit 1
fi

TS="$(date -u +%Y%m%dT%H%M%SZ)"
BDIR="${BACKUP_ROOT}/${TS}"
mkdir -p "$TARGET_STATE" "$BACKUP_ROOT" "$BDIR" "$TARGET_CIRRUS"
chmod 0700 "$TARGET_STATE"
: > "$BDIR/manifest.tsv"

# 1. Create cirrus firmware naming symlinks (never copying proprietary binaries into Git).
for dst in \
    "cs35l43-dsp1-spk-prot-xiaomi-bixi.wmfw" \
    "cs35l43-dsp1-spk-prot-xiaomi-bixi-b.bin" \
    "cs35l43-dsp1-spk-prot-xiaomi-bixi-tf.bin" \
    "cs35l43-dsp1-spk-prot-xiaomi-bixi-tb.bin"; do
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

# 3. Optionally verify and install bixi-speakers service + udev rule from bundle directory.
if [[ -n "$BUNDLE_DIR" ]]; then
    if [[ ! -d "$BUNDLE_DIR" ]]; then
        echo "setup_bixi_speakers_a: bundle directory not found: $BUNDLE_DIR" >&2
        exit 1
    fi
    if [[ -f "$BUNDLE_DIR/SHA256SUMS" ]]; then
        echo "[VERIFY] Checking SHA256SUMS in $BUNDLE_DIR ..."
        (
            cd "$BUNDLE_DIR"
            grep -E ' (bixi-speakers|bixi-speakers\.service|91-bixi-speakers\.rules)$' SHA256SUMS | sha256sum -c -
        )
    fi
    declare -A UNIT_MAP=(
        ["bixi-speakers"]="${ROOT_PREFIX}/usr/lib/phonewave/bixi-speakers:0755"
        ["bixi-speakers.service"]="${ROOT_PREFIX}/usr/lib/systemd/system/bixi-speakers.service:0644"
        ["91-bixi-speakers.rules"]="${ROOT_PREFIX}/usr/lib/udev/rules.d/91-bixi-speakers.rules:0644"
    )
    for f in "bixi-speakers" "bixi-speakers.service" "91-bixi-speakers.rules"; do
        spec="${UNIT_MAP[$f]}"
        dst="${spec%:*}"
        mode="${spec##*:}"
        if [[ ! -f "$BUNDLE_DIR/$f" ]]; then
            echo "setup_bixi_speakers_a: missing $BUNDLE_DIR/$f" >&2
            exit 1
        fi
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
echo "[DONE] Backup recorded at: $BDIR"
echo "       Rollback command:   $0 --rollback $BDIR"
echo "       Note: HiFi.conf was intentionally NOT modified; verify crus_calr.bin slot order"
echo "             and mixer_paths_sun_mtp.xml before removing ASPRX1 bypass in HiFi.conf."
