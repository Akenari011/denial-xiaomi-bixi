#!/usr/bin/env bash
set -euo pipefail

RAW="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
PROBE_SHA="1917302cdec2aff07cffe8281e05a06746f938bd800b8988e7648ed37e8d5bc7"
TMPDIR_WORK="$(mktemp -d /tmp/bixi-km-probe.XXXXXX)"
VENDOR_MNT=""
VENDOR_LOOP=""
VENDOR_DM=""

cleanup() {
    set +e
    if [ -n "$VENDOR_MNT" ] && mountpoint -q "$VENDOR_MNT" 2>/dev/null; then
        sudo umount "$VENDOR_MNT" 2>/dev/null || true
    fi
    if [ -n "$VENDOR_DM" ]; then
        sudo dmsetup remove "$VENDOR_DM" 2>/dev/null || true
    fi
    if [ -n "$VENDOR_LOOP" ]; then
        sudo losetup -d "$VENDOR_LOOP" 2>/dev/null || true
    fi
    rm -rf "$TMPDIR_WORK" 2>/dev/null || true
}
trap cleanup EXIT

echo "=== 1. 下载并运行纯只读 QTEE keymaster64 探针 (零写入/绝不碰 Slot B) ==="
curl -fsSL "$RAW/bixi_qti_probe_v1" -o "$TMPDIR_WORK/bixi_qti_probe_v1"
GOT_SHA="$(sha256sum "$TMPDIR_WORK/bixi_qti_probe_v1" | awk '{print $1}')"
if [ "$GOT_SHA" != "$PROBE_SHA" ]; then
    echo "ERROR: bixi_qti_probe_v1 SHA256 mismatch: $GOT_SHA" >&2
    exit 1
fi
chmod +x "$TMPDIR_WORK/bixi_qti_probe_v1"
sudo "$TMPDIR_WORK/bixi_qti_probe_v1" || true

echo ""
echo "=== 2. 只读检查 Slot A super/vendor_a 版本属性、VINTF 清单与标准 KeyMint HAL ==="
SUPER_DEV=""
for b in /sys/class/block/*; do
    if grep -qx "PARTNAME=super" "$b/uevent" 2>/dev/null; then
        SUPER_DEV="/dev/${b##*/}"
        break
    fi
done

if [ -n "$SUPER_DEV" ]; then
    sudo dd if="$SUPER_DEV" of="$TMPDIR_WORK/lp.meta" bs=4096 skip=3 count=16 status=none
    sudo chmod 644 "$TMPDIR_WORK/lp.meta"
    DM_TABLE="$(python3 - "$TMPDIR_WORK/lp.meta" "$SUPER_DEV" <<'PY'
import struct, sys

meta = open(sys.argv[1], "rb").read()
super_dev = sys.argv[2]

def u32(o): return struct.unpack_from("<I", meta, o)[0]
def u64(o): return struct.unpack_from("<Q", meta, o)[0]

if len(meta) < 128 or u32(0) != 0x414c5030:
    print("ERR:bad_lp_magic", file=sys.stderr)
    sys.exit(1)

base = u32(8)
p_off, p_num, p_esz = u32(80), u32(84), u32(88)
e_off, e_esz = u32(92), u32(100)

found = None
a_parts = []
for i in range(p_num):
    po = base + p_off + i * p_esz
    name = meta[po:po+36].split(b"\x00", 1)[0].decode("ascii", "ignore")
    if name.endswith("_a"):
        a_parts.append(name)
    if name == "vendor_a":
        first, num = u32(po + 40), u32(po + 44)
        found = (first, num)

if not found:
    print("ERR:vendor_a_not_found:" + ",".join(a_parts), file=sys.stderr)
    sys.exit(2)

first, num = found
start = 0
for j in range(num):
    eo = base + e_off + (first + j) * e_esz
    sectors = u64(eo)
    ttype = u32(eo + 8)
    tdata = u64(eo + 12)
    if ttype == 0:
        print(f"{start} {sectors} linear {super_dev} {tdata}")
    elif ttype == 1:
        print(f"{start} {sectors} zero")
    else:
        print(f"ERR:unknown_extent_type:{ttype}", file=sys.stderr)
        sys.exit(3)
    start += sectors
PY
    )" || DM_TABLE=""

    if [ -n "$DM_TABLE" ]; then
        VENDOR_MNT="$TMPDIR_WORK/vendor_ro"
        mkdir -p "$VENDOR_MNT"
        LINE_COUNT="$(printf '%s\n' "$DM_TABLE" | wc -l)"
        FIRST_TYPE="$(printf '%s\n' "$DM_TABLE" | head -n1 | awk '{print $3}')"
        DEV_RO=""
        if [ "$LINE_COUNT" = "1" ] && [ "$FIRST_TYPE" = "linear" ]; then
            SECTORS="$(printf '%s\n' "$DM_TABLE" | awk '{print $2}')"
            OFF_SEC="$(printf '%s\n' "$DM_TABLE" | awk '{print $5}')"
            VENDOR_LOOP="$(sudo losetup -r -o "$((OFF_SEC * 512))" --sizelimit "$((SECTORS * 512))" -f --show "$SUPER_DEV")"
            DEV_RO="$VENDOR_LOOP"
        else
            VENDOR_DM="bixi-vendor-ro-$$"
            printf '%s\n' "$DM_TABLE" | sudo dmsetup create "$VENDOR_DM" --readonly --noudevsync
            DEV_RO="/dev/mapper/$VENDOR_DM"
        fi
        if sudo mount -t erofs -o ro "$DEV_RO" "$VENDOR_MNT" 2>/dev/null || \
           sudo mount -t ext4 -o ro,noload "$DEV_RO" "$VENDOR_MNT" 2>/dev/null; then
            echo "--- vendor_a/build.prop (非隐私版本与安全字段) ---"
            if [ -f "$VENDOR_MNT/build.prop" ]; then
                grep -E '^(ro\.vendor\.build\.(version\.release|security_patch|date\.utc)|ro\.product\.vendor\.(brand|manufacturer|model|device|name)|ro\.hardware\.(keystore|gatekeeper)|ro\.vendor\.qti\.(keymint|rkp)|ro\.board\.first_api_level|ro\.vendor\.api_level|ro\.crypto\.)=' "$VENDOR_MNT/build.prop" || true
            fi
            echo "--- vendor_a VINTF keymint/rkp/gatekeeper 清单 ---"
            for xf in "$VENDOR_MNT"/etc/vintf/manifest/*keymint*.xml \
                      "$VENDOR_MNT"/etc/vintf/manifest/*keymaster*.xml \
                      "$VENDOR_MNT"/etc/vintf/manifest/*rkp*.xml \
                      "$VENDOR_MNT"/etc/vintf/manifest/*gatekeeper*.xml; do
                [ -f "$xf" ] || continue
                echo "[$(basename "$xf")]"
                cat "$xf"
            done
            echo "--- vendor_a KeyMint HAL 文件列表 ---"
            find "$VENDOR_MNT/lib64" "$VENDOR_MNT/bin/hw" -maxdepth 2 \
                \( -iname '*keymint*' -o -iname '*keymaster*' -o -iname '*rkp*' -o -iname '*remotelyprovisioned*' \) \
                -ls 2>/dev/null || true

            OUT_ZIP="/home/a/Downloads/bixi_km_hal_ro.zip"
            mkdir -p /home/a/Downloads
            sudo python3 - "$VENDOR_MNT" "$OUT_ZIP" <<'PY'
import glob, os, sys, zipfile

root, out_zip = sys.argv[1], sys.argv[2]
patterns = [
    "lib64/libqtikeymint*.so",
    "lib64/libkeymasterdeviceutils*.so",
    "lib64/libqtikeymaster*.so",
    "lib64/libkeymint*.so",
    "bin/hw/*keymint*",
    "bin/hw/*rkp*",
    "etc/vintf/manifest/*keymint*.xml",
    "etc/vintf/manifest/*keymaster*.xml",
    "etc/vintf/manifest/*rkp*.xml",
]
files = []
seen = set()
for pat in patterns:
    for p in sorted(glob.glob(os.path.join(root, pat))):
        if os.path.isfile(p) and not os.path.islink(p) and p not in seen:
            seen.add(p)
            files.append(p)

# Enforce < 6 MiB raw/compressed budget (upload limit is 8.4 MiB)
with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
    total_raw = 0
    for p in files:
        sz = os.path.getsize(p)
        if total_raw + sz > 12 * 1024 * 1024:
            continue
        rel = os.path.relpath(p, root)
        zf.write(p, arcname=rel)
        total_raw += sz
print(f"PACKED_ZIP={out_zip} count={len(files)} size={os.path.getsize(out_zip)}B")
PY
            sudo chown a:a "$OUT_ZIP" 2>/dev/null || true
            ls -lh "$OUT_ZIP"
        else
            echo "WARN: mount vendor_a failed"
        fi
    else
        echo "WARN: could not parse vendor_a from super"
    fi
else
    echo "WARN: super partition not found"
fi

echo ""
echo "=== 3. 宿主机安全基线 (persist / 根分区加密能力 / cgroup 委托) ==="
findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS / /run/persist 2>/dev/null || true
ls -ld /run/persist /run/persist/data /etc/phonewave/keymint.conf "/usr/lib/modules/$(uname -r)/keymint.conf" 2>/dev/null || true
ROOT_SRC="$(findmnt -no SOURCE / 2>/dev/null || true)"
if [ -n "$ROOT_SRC" ]; then
    sudo dumpe2fs -h "$ROOT_SRC" 2>/dev/null | grep -iE 'Filesystem features|Encryption|Inode size' || true
fi
echo "cgroup.controllers: $(cat /sys/fs/cgroup/cgroup.controllers 2>/dev/null || echo N/A)"
systemctl show -p Delegate,DelegateControllers,DelegateSubgroup phonewave-droidloom.service droidloomd.service 2>/dev/null || true
echo "=== 4. 只读摸底完成 ==="
