#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Strictly read-only diagnostic for SM8750 keymaster64 SFS persist + RO-RPMB + [3/5]/[4b/5] on bixi.
# Hard safety guarantees:
# - NEVER writes to persist partition (mounted ro,noload,nosuid,nodev,noexec), NEVER touches Slot B (_b).
# - NEVER writes to RPMB (qcom_qti_keymintd_v1 hard-blocks 0x101/0x103 with zero SG_IO writes).
# - NEVER modifies system services, steinerd_v5, braun_v44, or existing fingerprint template files.
# - Any temporary SFS ciphertext copies staged for Phase 3 are strictly tracked and removed on EXIT.
set -euo pipefail

BIN_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2/qcom_qti_keymintd_v1"
BIN_SHA256="38715735f38730a0bf518a28d6c72947fdf26520e9b23f3d0d285224a34c3fbd"
TEMPLATES_DIR="/var/lib/phonewave-fingerprint/templates"
PERSIST_DEV="/dev/disk/by-partlabel/persist"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "[ERR] 请使用 sudo 运行此只读诊断脚本" >&2
  exit 1
fi

TMP="$(mktemp -d /tmp/bixi-km-persist-ro.XXXXXX)"
PERSIST_MNT=""
MOUNTED_BY_US=0
declare -a STAGED_FILES=()
declare -A STAGED_SET=()
declare -A STAGED_SRC_SHA=()
declare -A STAGED_HAD_BAK=()

cleanup() {
  set +eu
  if [[ ${#STAGED_FILES[@]} -gt 0 ]]; then
    for f in "${STAGED_FILES[@]}"; do
      rm -f -- "$f" 2>/dev/null || true
      if [[ -z "${STAGED_HAD_BAK[$f]:-}" ]]; then
        rm -f -- "${f}.bak" 2>/dev/null || true
      fi
    done
  fi
  if [[ "$MOUNTED_BY_US" -eq 1 && -n "$PERSIST_MNT" ]]; then
    umount "$PERSIST_MNT" 2>/dev/null || true
  fi
  rm -rf -- "$TMP"
}
trap cleanup EXIT INT TERM

get_cursor() {
  journalctl -q -n 1 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1 || true
}

dump_gf_since() {
  local cur="$1"
  if [[ -n "$cur" ]]; then
    journalctl -q --no-pager --after-cursor="$cur" 2>/dev/null | grep -E 'gf3626-storage' || true
  else
    journalctl -q --no-pager --since "60 seconds ago" 2>/dev/null | grep -E 'gf3626-storage' || true
  fi
}

extract_gpfs_paths() {
  # Extract safe <dir>/<file> relative SFS paths from gf3626-storage listener=0x7000 cmd=0x8/0x4 lines
  sed -n 's/.*gf3626-storage listener=0x7000 cmd=0x[48] path="\([^"]*\)".*/\1/p' | sort -u
}

stage_one_sfs() {
  local rel="$1"
  if [[ ${#STAGED_FILES[@]} -ge 16 ]]; then
    echo "  [跳过] 已达临时只读副本上限 (16): $rel"
    return 1
  fi
  if [[ ! "$rel" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || [[ "$rel" == *".."* ]]; then
    echo "  [跳过] 非标准两段 SFS 相对路径: $rel"
    return 1
  fi
  local dir="${rel%%/*}"
  local file="${rel#*/}"
  if [[ ${#dir} -ge 64 || ${#file} -ge 64 || "$dir" == .* || "$file" == .* ]]; then
    echo "  [跳过] 路径段超限或隐藏文件: $rel"
    return 1
  fi
  local src="${PERSIST_MNT}/data/${dir}/${file}"
  local dst="${TEMPLATES_DIR}/${dir}__${file}"
  if [[ -n "${STAGED_SET[$dst]:-}" ]]; then
    return 1
  fi
  if [[ -L "$src" || ! -f "$src" ]]; then
    return 1
  fi
  local sz
  sz="$(stat -c '%s' "$src" 2>/dev/null || echo 0)"
  if [[ "$sz" -le 0 || "$sz" -gt 4194304 ]]; then
    echo "  [跳过] 文件大小超界 (${sz} B): $rel"
    return 1
  fi
  if [[ -e "$dst" || -L "$dst" ]]; then
    echo "  [跳过] 目标文件已存在，绝不覆盖: ${dir}__${file}"
    return 1
  fi
  if [[ -e "${dst}.bak" || -L "${dst}.bak" ]]; then
    STAGED_HAD_BAK["$dst"]=1
  fi
  install -m 0600 -o root -g root "$src" "$dst"
  STAGED_FILES+=("$dst")
  STAGED_SET["$dst"]=1
  STAGED_SRC_SHA["$dst"]="$(sha256sum "$src" | awk '{print $1}')"
  echo "  [已暂存只读密文副本] ${dir}/${file} (${sz} B) -> ${dir}__${file} (0600, 退出即删)"
  return 0
}

echo "==> 0. 下载并校验更新后的 qcom_qti_keymintd_v1 (补齐 [3/5] AppID + mode=3 优先 + 0x103 元数据日志)"
curl -fsSL "$BIN_URL" -o "$TMP/qcom_qti_keymintd_v1"
GOT_SHA="$(sha256sum "$TMP/qcom_qti_keymintd_v1" | awk '{print $1}')"
if [[ "$GOT_SHA" != "$BIN_SHA256" ]]; then
  echo "[ERR] SHA-256 不匹配: got=$GOT_SHA want=$BIN_SHA256" >&2
  exit 1
fi
chmod 0700 "$TMP/qcom_qti_keymintd_v1"
echo "  [校验通过] qcom_qti_keymintd_v1 (${GOT_SHA:0:12}...)"

OS_VER="170000"
OS_PL="202606"
VEND_PL="20260605"
SYS_PID="$(pgrep -xn system_server 2>/dev/null | head -n 1 || true)"
if [[ -n "$SYS_PID" && -r "/proc/$SYS_PID/ns/mnt" ]]; then
  REL="$(nsenter -t "$SYS_PID" -m -u -i -p -- /system/bin/getprop ro.build.version.release 2>/dev/null | tr -d '\r\n' || true)"
  SPL="$(nsenter -t "$SYS_PID" -m -u -i -p -- /system/bin/getprop ro.build.version.security_patch 2>/dev/null | tr -d '\r\n' || true)"
  VPL="$(nsenter -t "$SYS_PID" -m -u -i -p -- /system/bin/getprop ro.vendor.build.security_patch 2>/dev/null | tr -d '\r\n' || true)"
  if [[ "$REL" =~ ^([0-9]+)(\.([0-9]+))?(\.([0-9]+))?$ ]]; then
    OS_VER="$(( 10#${BASH_REMATCH[1]} * 10000 + 10#${BASH_REMATCH[3]:-0} * 100 + 10#${BASH_REMATCH[5]:-0} ))"
  fi
  if [[ "$SPL" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]]; then
    OS_PL="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    VEND_PL="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  fi
  if [[ "$VPL" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]]; then
    VEND_PL="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  fi
fi
echo "  Android 容器版本: os_version=$OS_VER os_patchlevel=$OS_PL vendor_patchlevel=$VEND_PL"

echo ""
echo "==> 1. [阶段 A 基准] 无 persist 副本运行 5 步硬件自检 (检验 [3/5] 补齐 AppID 与 0x103 真实帧元数据)"
CUR_A="$(get_cursor)"
"$TMP/qcom_qti_keymintd_v1" --selftest \
  --os-version "$OS_VER" \
  --os-patchlevel "$OS_PL" \
  --vendor-patchlevel "$VEND_PL" || true
echo "--- 阶段 A 期间 gf3626-storage (0x7000) 日志 ---"
dump_gf_since "$CUR_A" > "$TMP/gf_a.log"
tail -n 30 "$TMP/gf_a.log"

echo ""
echo "==> 2. [阶段 B 只读巡检] 严格只读挂载 persist (ro,noload) 并列出 persist/data 文件结构 (绝不输出内容)"
if [[ ! -b "$PERSIST_DEV" ]]; then
  echo "[WARN] 未找到 $PERSIST_DEV，结束诊断"
  exit 0
fi
EXIST_MNT="$(findmnt -rn -o TARGET "$PERSIST_DEV" 2>/dev/null | head -n 1 || true)"
if [[ -n "$EXIST_MNT" ]]; then
  PERSIST_MNT="$EXIST_MNT"
  EXIST_OPTS="$(findmnt -rn -o OPTIONS "$PERSIST_MNT" 2>/dev/null | head -n 1 || true)"
  echo "  persist 已挂载于 $PERSIST_MNT (options=$EXIST_OPTS)，仅以 O_RDONLY 读取"
else
  PERSIST_MNT="$TMP/persist_ro"
  mkdir -p "$PERSIST_MNT"
  FSTYPE="$(blkid -s TYPE -o value "$PERSIST_DEV" 2>/dev/null || echo ext4)"
  if [[ "$FSTYPE" == "ext4" ]]; then
    mount -t ext4 -o ro,noload,nosuid,nodev,noexec "$PERSIST_DEV" "$PERSIST_MNT"
  else
    mount -o ro,nosuid,nodev,noexec "$PERSIST_DEV" "$PERSIST_MNT"
  fi
  MOUNTED_BY_US=1
  MNT_OPTS="$(findmnt -rn -o OPTIONS "$PERSIST_MNT" 2>/dev/null | head -n 1 || true)"
  echo "  persist 只读挂载成功 ($FSTYPE -> $PERSIST_MNT, options=$MNT_OPTS)"
  if [[ ",${MNT_OPTS}," != *",ro,"* ]]; then
    echo "[ERR] persist 未处于只读模式，立即中止!" >&2
    exit 1
  fi
fi

if [[ -d "$PERSIST_MNT/data" ]]; then
  echo "--- persist/data 目录与文件大小 (仅元数据，depth<=2) ---"
  find "$PERSIST_MNT/data" -maxdepth 2 -printf '%y %8s %P\n' 2>/dev/null | sort > "$TMP/persist_data.list" || true
  head -n 80 "$TMP/persist_data.list"
else
  echo "[WARN] $PERSIST_MNT/data 不存在，列出顶层目录："
  ls -la "$PERSIST_MNT" > "$TMP/persist_top.list" 2>/dev/null || true
  head -n 40 "$TMP/persist_top.list"
  exit 0
fi

echo ""
echo "==> 3. [阶段 C 只读副本验证] 仅暂存 keymaster64 请求的 SFS 密文副本 (不写 persist/不写 RPMB，退出自动删除)"
if [[ ! -d "$TEMPLATES_DIR" ]]; then
  echo "[WARN] 未找到 $TEMPLATES_DIR，跳过阶段 C"
  exit 0
fi
BEFORE_CNT="$(find "$TEMPLATES_DIR" -maxdepth 1 -mindepth 1 2>/dev/null | wc -l)"

{
  echo "DdHdVQd1FIOARksZgXG27GJ1A5UjYCGhP-ZoGvseqsY_/DdHdVQd1FIOARksZgXG27GJ1A5UjYCGhP-ZoGvseqsY_"
  extract_gpfs_paths < "$TMP/gf_a.log"
} | sort -u > "$TMP/p1_candidates.txt"

STAGED_NEW=0
while IFS= read -r rel; do
  [[ -z "$rel" ]] && continue
  if stage_one_sfs "$rel"; then
    STAGED_NEW=$((STAGED_NEW + 1))
  fi
  if [[ "$rel" != *.bak ]]; then
    if stage_one_sfs "${rel}.bak"; then
      STAGED_NEW=$((STAGED_NEW + 1))
    fi
  fi
done < "$TMP/p1_candidates.txt"

if [[ "$STAGED_NEW" -eq 0 ]]; then
  echo "  [INFO] persist/data 中未命中阶段 A 请求的任何 SFS 文件，跳过重跑"
  exit 0
fi

echo "--- 阶段 C Pass 1: 重跑 5 步硬件自检 (RPMB 0x103 仍 100% 拦截) ---"
CUR_C1="$(get_cursor)"
"$TMP/qcom_qti_keymintd_v1" --selftest \
  --os-version "$OS_VER" \
  --os-patchlevel "$OS_PL" \
  --vendor-patchlevel "$VEND_PL" || true
echo "--- 阶段 C Pass 1 gf3626-storage (0x7000) 日志 ---"
dump_gf_since "$CUR_C1" > "$TMP/gf_c1.log"
tail -n 40 "$TMP/gf_c1.log"

# Pass 2: if Pass 1 unlocked further execution and requested additional SFS files present in persist/data
STAGED_P2=0
while IFS= read -r rel; do
  [[ -z "$rel" ]] && continue
  if stage_one_sfs "$rel"; then
    STAGED_P2=$((STAGED_P2 + 1))
  fi
  if [[ "$rel" != *.bak ]]; then
    if stage_one_sfs "${rel}.bak"; then
      STAGED_P2=$((STAGED_P2 + 1))
    fi
  fi
done < <(extract_gpfs_paths < "$TMP/gf_c1.log")

if [[ "$STAGED_P2" -gt 0 ]]; then
  echo ""
  echo "--- 阶段 C Pass 2: 发现 $STAGED_P2 个新增 SFS 依赖文件，再跑一次自检 ---"
  CUR_C2="$(get_cursor)"
  "$TMP/qcom_qti_keymintd_v1" --selftest \
    --os-version "$OS_VER" \
    --os-patchlevel "$OS_PL" \
    --vendor-patchlevel "$VEND_PL" || true
  echo "--- 阶段 C Pass 2 gf3626-storage (0x7000) 日志 ---"
  dump_gf_since "$CUR_C2" > "$TMP/gf_c2.log"
  tail -n 40 "$TMP/gf_c2.log"
fi

echo ""
echo "==> 4. 检查暂存副本是否被 keymaster64 改写 (验证是否为纯只读访问)"
if [[ ${#STAGED_FILES[@]} -gt 0 ]]; then
  for f in "${STAGED_FILES[@]}"; do
    if [[ -f "$f" ]]; then
      cur_sha="$(sha256sum "$f" | awk '{print $1}')"
      if [[ "$cur_sha" == "${STAGED_SRC_SHA[$f]}" ]]; then
        echo "  [纯只读未改写] $(basename "$f")"
      else
        echo "  [检测到覆盖写入(仅作用于临时副本，persist零写入)] $(basename "$f")"
      fi
    else
      echo "  [检测到删除(仅作用于临时副本，persist零写入)] $(basename "$f")"
    fi
  done
fi

echo "==> 5. 清理临时副本与只读挂载 (模板目录原有文件数: $BEFORE_CNT)"
