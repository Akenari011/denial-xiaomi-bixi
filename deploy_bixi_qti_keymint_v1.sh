#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Dual-boot safe SM8750 QTI KeyMint V3 + RKP V3 host proxy deployment & verification for Xiaomi MIX Flip 2 (bixi).
# Hard safety guarantees:
# - Strictly read-only persist (/run/bixi_persist_ro mounted ro,noload,nosuid,nodev,noexec,nofail + ReadOnlyPaths + C ST_RDONLY check).
# - Strictly read-only RPMB (0x2000 double-gated to type 2/4 reads only; 0x101/0x103 hard-blocked).
# - Same-inode BindReadOnlyPaths on both gf3626-qtee-resident and fprintd (zero disk touch to pacman files, preserves 10-cap-ptrace.conf).
# - Active fprintd-list self-check + 5-step hardware TEE self-check + full atomic rollback on any failure.
set -euo pipefail

BIN_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2/qcom_qti_keymintd_v1"
BIN_SHA256="69e026f7089deb7f76990a3c381c64fe1d4a71877022bf512ee108899d93d99e"
GF_BIN_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2/gf3626_qtee_worker_bixi"
GF_BIN_SHA256="fd98d9932ce069782c3daa446f4a77d52050676ffdf632ecd196075089d78c71"

INSTALL_DIR="/usr/local/lib/bixi-keymint"
INSTALL_BIN="${INSTALL_DIR}/qcom-qti-keymintd"
INSTALL_GF_BIN="${INSTALL_DIR}/gf3626-qtee-worker"
STOCK_GF_BIN="/usr/lib/phonewave-fingerprint/gf3626-qtee-worker"

PERSIST_DEV="/dev/disk/by-partlabel/persist"
PERSIST_RO_DIR="/run/bixi_persist_ro"
PERSIST_RO_UNIT="/etc/systemd/system/run-bixi_persist_ro.mount"
DROPIN_GF_OLD="/etc/systemd/system/gf3626-qtee-resident.service.d/bixi-ro-persist.conf"
DROPIN_GF_SVC="/etc/systemd/system/gf3626-qtee-resident.service.d/85-bixi-ro-persist.conf"
DROPIN_FP_SVC="/etc/systemd/system/fprintd.service.d/85-bixi-ro-persist.conf"
DROPIN_KM_SOCK="/etc/systemd/system/qcom-keymint.socket.d/bixi-qti.conf"
DROPIN_KM_SVC="/etc/systemd/system/qcom-keymint.service.d/bixi-qti.conf"
DROPIN_DL="/etc/systemd/system/droidloomd.service.d/bixi-cpuset.conf"

if [[ "$(id -u)" -ne 0 ]]; then
  echo "[ERR] 请使用 sudo 运行此脚本" >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  TARGET_USER="$(awk -F: '$3 == 1000 {print $1; exit}' /etc/passwd || true)"
fi
TARGET_UID=""
if [[ -n "$TARGET_USER" ]]; then
  TARGET_UID="$(id -u "$TARGET_USER" 2>/dev/null || true)"
fi

USER_RUNTIME_DIR=""
USER_BUS_SOCK=""
USER_WAYLAND=""
if [[ -n "$TARGET_UID" && -d "/run/user/${TARGET_UID}" ]]; then
  USER_RUNTIME_DIR="/run/user/${TARGET_UID}"
  if [[ -S "${USER_RUNTIME_DIR}/bus" ]]; then
    USER_BUS_SOCK="unix:path=${USER_RUNTIME_DIR}/bus"
  fi
  for ws in "${USER_RUNTIME_DIR}"/wayland-*; do
    if [[ -S "$ws" ]]; then
      USER_WAYLAND="$(basename "$ws")"
      break
    fi
  done
fi

run_as_user() {
  if [[ -z "$TARGET_USER" || -z "$USER_RUNTIME_DIR" || -z "$USER_BUS_SOCK" ]]; then
    return 125
  fi
  local env_args=(
    "XDG_RUNTIME_DIR=${USER_RUNTIME_DIR}"
    "DBUS_SESSION_BUS_ADDRESS=${USER_BUS_SOCK}"
  )
  if [[ -n "$USER_WAYLAND" ]]; then
    env_args+=("WAYLAND_DISPLAY=${USER_WAYLAND}")
  fi
  runuser -u "$TARGET_USER" -- env "${env_args[@]}" "$@"
}

find_system_server_pid() {
  local pid=""
  if command -v pgrep >/dev/null 2>&1; then
    pid="$(pgrep -xn system_server 2>/dev/null || true)"
  fi
  if [[ -z "$pid" ]] && command -v pidof >/dev/null 2>&1; then
    pid="$(pidof -s system_server 2>/dev/null || true)"
  fi
  echo "$pid"
}

echo "==> 0. 记录自编译 steinerd_v5 / braun_v44 哈希与前置检查"
STEINER_BEFORE="$(sha256sum /usr/bin/steinerd 2>/dev/null | awk '{print substr($1,1,12)}' || echo missing)"
BRAUN_BEFORE="$(sha256sum /usr/bin/braun 2>/dev/null | awk '{print substr($1,1,12)}' || echo missing)"
echo "  steinerd=${STEINER_BEFORE}  braun=${BRAUN_BEFORE}  desktop_user=${TARGET_USER:-none}(uid=${TARGET_UID:-?})  wayland=${USER_WAYLAND:-none}"

if [[ ! -c /dev/tee0 ]]; then
  echo "[ERR] /dev/tee0 不存在，无法连接 SM8750 QTEE" >&2
  exit 1
fi
if [[ ! -b "$PERSIST_DEV" ]]; then
  echo "[ERR] $PERSIST_DEV 不存在，无法建立只读 persist 挂载" >&2
  exit 1
fi
if [[ ! -f "$STOCK_GF_BIN" ]]; then
  echo "[ERR] $STOCK_GF_BIN 不存在，无法建立同 inode 只读绑定" >&2
  exit 1
fi

TMPDIR_WORK="$(mktemp -d /tmp/bixi-qti-km-deploy.XXXXXX)"
cleanup() {
  set +eu
  rm -rf "$TMPDIR_WORK"
}
trap cleanup EXIT

HAD_PREV_BIN=0
HAD_PREV_GF_BIN=0
HAD_PREV_PERSIST_UNIT=0
HAD_PREV_GF_DROPIN=0
HAD_PREV_FP_DROPIN=0
HAD_PREV_KM_SOCK=0
HAD_PREV_KM_SVC=0
WAS_SOCK_ACTIVE=0

[[ -f "$INSTALL_BIN" ]] && { cp -a "$INSTALL_BIN" "${TMPDIR_WORK}/prev_bin"; HAD_PREV_BIN=1; }
[[ -f "$INSTALL_GF_BIN" ]] && { cp -a "$INSTALL_GF_BIN" "${TMPDIR_WORK}/prev_gf_bin"; HAD_PREV_GF_BIN=1; }
[[ -f "$PERSIST_RO_UNIT" ]] && { cp -a "$PERSIST_RO_UNIT" "${TMPDIR_WORK}/prev_persist_unit"; HAD_PREV_PERSIST_UNIT=1; }
[[ -f "$DROPIN_GF_SVC" ]] && { cp -a "$DROPIN_GF_SVC" "${TMPDIR_WORK}/prev_gf_dropin"; HAD_PREV_GF_DROPIN=1; }
[[ -f "$DROPIN_FP_SVC" ]] && { cp -a "$DROPIN_FP_SVC" "${TMPDIR_WORK}/prev_fp_dropin"; HAD_PREV_FP_DROPIN=1; }
[[ -f "$DROPIN_KM_SOCK" ]] && { cp -a "$DROPIN_KM_SOCK" "${TMPDIR_WORK}/prev_km_sock"; HAD_PREV_KM_SOCK=1; }
[[ -f "$DROPIN_KM_SVC" ]] && { cp -a "$DROPIN_KM_SVC" "${TMPDIR_WORK}/prev_km_svc"; HAD_PREV_KM_SVC=1; }
if systemctl is-active --quiet qcom-keymint.socket 2>/dev/null; then
  WAS_SOCK_ACTIVE=1
fi

rollback_all() {
  set +e
  echo "[ROLLBACK] 正在原子恢复全部二进制、KeyMint/指纹配置与挂载..."
  systemctl stop qcom-keymint.service qcom-keymint.socket 2>/dev/null || true
  if [[ "$HAD_PREV_KM_SOCK" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_km_sock" "$DROPIN_KM_SOCK"
  else
    rm -f "$DROPIN_KM_SOCK"
  fi
  if [[ "$HAD_PREV_KM_SVC" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_km_svc" "$DROPIN_KM_SVC"
  else
    rm -f "$DROPIN_KM_SVC"
  fi
  if [[ "$WAS_SOCK_ACTIVE" -eq 0 ]]; then
    systemctl disable qcom-keymint.socket 2>/dev/null || true
    rm -f /run/keymint/worker.sock 2>/dev/null || true
  fi
  if [[ "$HAD_PREV_BIN" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_bin" "$INSTALL_BIN"
  else
    rm -f "$INSTALL_BIN"
  fi
  if [[ "$HAD_PREV_GF_BIN" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_gf_bin" "$INSTALL_GF_BIN"
  else
    rm -f "$INSTALL_GF_BIN"
  fi
  rm -f "$DROPIN_GF_OLD" 2>/dev/null || true
  if [[ "$HAD_PREV_GF_DROPIN" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_gf_dropin" "$DROPIN_GF_SVC"
  else
    rm -f "$DROPIN_GF_SVC"
  fi
  if [[ "$HAD_PREV_FP_DROPIN" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_fp_dropin" "$DROPIN_FP_SVC"
  else
    rm -f "$DROPIN_FP_SVC"
  fi
  # Restart gf3626-qtee-resident and fprintd first so persist_ro_fd & private mount ns
  # are released before unmounting run-bixi_persist_ro.mount (prevents EBUSY).
  systemctl daemon-reload 2>/dev/null || true
  systemctl restart gf3626-qtee-resident.service fprintd.service 2>/dev/null || true
  if [[ "$HAD_PREV_PERSIST_UNIT" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_persist_unit" "$PERSIST_RO_UNIT"
    systemctl daemon-reload 2>/dev/null || true
  else
    systemctl stop run-bixi_persist_ro.mount 2>/dev/null || true
    systemctl disable run-bixi_persist_ro.mount 2>/dev/null || true
    rm -f "$PERSIST_RO_UNIT"
    systemctl daemon-reload 2>/dev/null || true
    rmdir "$PERSIST_RO_DIR" 2>/dev/null || true
  fi
  if [[ "$WAS_SOCK_ACTIVE" -eq 1 ]]; then
    systemctl start qcom-keymint.socket 2>/dev/null || true
  fi
  echo "[ROLLBACK] 回滚完成: gf3626=$(systemctl is-active gf3626-qtee-resident.service 2>/dev/null || true) fprintd=$(systemctl is-active fprintd.service 2>/dev/null || true)"
}

echo "==> 1. 下载并校验静态 aarch64 代理 (含 0x91 修复) 与只读 persist 共享 GPFS 组件"
curl -fsSL --retry 3 "$BIN_URL" -o "${TMPDIR_WORK}/qcom_qti_keymintd_v1"
GOT_SHA="$(sha256sum "${TMPDIR_WORK}/qcom_qti_keymintd_v1" | awk '{print $1}')"
if [[ "$GOT_SHA" != "$BIN_SHA256" ]]; then
  echo "[ERR] qcom_qti_keymintd_v1 SHA-256 校验失败: got=${GOT_SHA} want=${BIN_SHA256}" >&2
  exit 1
fi
echo "  [校验通过] qcom_qti_keymintd_v1 (${GOT_SHA:0:12}...)"

curl -fsSL --retry 3 "$GF_BIN_URL" -o "${TMPDIR_WORK}/gf3626_qtee_worker_bixi"
GOT_GF_SHA="$(sha256sum "${TMPDIR_WORK}/gf3626_qtee_worker_bixi" | awk '{print $1}')"
if [[ "$GOT_GF_SHA" != "$GF_BIN_SHA256" ]]; then
  echo "[ERR] gf3626_qtee_worker_bixi SHA-256 校验失败: got=${GOT_GF_SHA} want=${GF_BIN_SHA256}" >&2
  exit 1
fi
echo "  [校验通过] gf3626_qtee_worker_bixi (${GOT_GF_SHA:0:12}...)"

install -d -m 0755 "$INSTALL_DIR"
install -m 0755 -o root -g root "${TMPDIR_WORK}/qcom_qti_keymintd_v1" "${INSTALL_BIN}.new"
mv -f "${INSTALL_BIN}.new" "$INSTALL_BIN"
install -m 0755 -o root -g root "${TMPDIR_WORK}/gf3626_qtee_worker_bixi" "${INSTALL_GF_BIN}.new"
mv -f "${INSTALL_GF_BIN}.new" "$INSTALL_GF_BIN"

echo "==> 1b. 配置四层只读 persist 挂载 + 双服务同 inode BindReadOnlyPaths + 指纹实测闸门"
PERSIST_FSTYPE="$(blkid -s TYPE -o value "$PERSIST_DEV" 2>/dev/null || true)"
[[ -n "$PERSIST_FSTYPE" ]] || PERSIST_FSTYPE="ext4"
if [[ "$PERSIST_FSTYPE" == "ext4" ]]; then
  PERSIST_OPTS="ro,noload,nosuid,nodev,noexec,nofail"
else
  PERSIST_OPTS="ro,nosuid,nodev,noexec,nofail"
fi

cat > "$PERSIST_RO_UNIT" <<EOF
[Unit]
Description=Strictly Read-Only Persist Partition for Bixi QTEE KeyMint
DefaultDependencies=no
After=local-fs-pre.target
Before=local-fs.target gf3626-qtee-resident.service umount.target
Conflicts=umount.target

[Mount]
What=${PERSIST_DEV}
Where=${PERSIST_RO_DIR}
Type=${PERSIST_FSTYPE}
Options=${PERSIST_OPTS}

[Install]
WantedBy=local-fs.target
EOF

# Remove any legacy drop-in name; use 85-bixi-ro-persist.conf so it merges AFTER 10-cap-ptrace.conf
# without resetting CapabilityBoundingSet=, keeping CAP_SYS_PTRACE intact alongside CAP_DAC_READ_SEARCH.
rm -f "$DROPIN_GF_OLD" 2>/dev/null || true
install -d -m 0755 /etc/systemd/system/gf3626-qtee-resident.service.d
cat > "$DROPIN_GF_SVC" <<EOF
[Unit]
After=run-bixi_persist_ro.mount
Wants=run-bixi_persist_ro.mount

[Service]
ReadOnlyPaths=-${PERSIST_RO_DIR}
BindReadOnlyPaths=${INSTALL_GF_BIN}:${STOCK_GF_BIN}
CapabilityBoundingSet=CAP_DAC_READ_SEARCH
EOF

install -d -m 0755 /etc/systemd/system/fprintd.service.d
cat > "$DROPIN_FP_SVC" <<EOF
[Service]
BindReadOnlyPaths=${INSTALL_GF_BIN}:${STOCK_GF_BIN}
EOF

systemctl daemon-reload
if ! systemctl start run-bixi_persist_ro.mount; then
  echo "[ERR] run-bixi_persist_ro.mount 启动失败" >&2
  rollback_all
  exit 1
fi
MNT_OPTS="$(findmnt -rn -o OPTIONS "$PERSIST_RO_DIR" 2>/dev/null | head -n 1 || true)"
echo "  ${PERSIST_RO_DIR} 挂载选项: ${MNT_OPTS}"
if [[ ",${MNT_OPTS}," != *",ro,"* ]]; then
  echo "[ERR] ${PERSIST_RO_DIR} 未处于只读模式，立即中止并回滚！" >&2
  rollback_all
  exit 1
fi

GF_CAPS="$(systemctl show -p CapabilityBoundingSet --value gf3626-qtee-resident.service 2>/dev/null || true)"
echo "  gf3626-qtee-resident CapabilityBoundingSet: ${GF_CAPS}"
if [[ " ${GF_CAPS} " != *" cap_sys_ptrace "* || " ${GF_CAPS} " != *" cap_dac_read_search "* ]]; then
  echo "[ERR] gf3626 能力集未同时包含 cap_sys_ptrace 与 cap_dac_read_search，立即回滚！" >&2
  rollback_all
  exit 1
fi

systemctl restart gf3626-qtee-resident.service || true
GF_ACTIVE=0
for _ in 1 2 3 4 5; do
  if systemctl is-active --quiet gf3626-qtee-resident.service 2>/dev/null; then
    GF_ACTIVE=1
    break
  fi
  sleep 1
done
if [[ "$GF_ACTIVE" -ne 1 ]]; then
  echo "[ERR] gf3626-qtee-resident.service 未能正常启动，立即回滚保护指纹！" >&2
  journalctl -u gf3626-qtee-resident.service -n 20 --no-pager 2>&1 || true
  rollback_all
  exit 1
fi

systemctl restart fprintd.service || true
sleep 1
if ! systemctl is-active --quiet fprintd.service 2>/dev/null; then
  echo "[ERR] fprintd.service 未能正常启动，立即回滚保护指纹！" >&2
  journalctl -u fprintd.service -n 20 --no-pager 2>&1 || true
  rollback_all
  exit 1
fi

# Active end-to-end fingerprint check: verifies fprintd -> helper -> gf3626-qtee-worker connects
# to resident worker with matching st_dev/st_ino (zero service=-99 fallback!).
if command -v fprintd-list >/dev/null 2>&1 && [[ -n "$TARGET_USER" ]]; then
  CUR_FP="$(journalctl -q -n 1 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1 || true)"
  if ! timeout 12 fprintd-list "$TARGET_USER" > "${TMPDIR_WORK}/fprintd_list.log" 2>&1; then
    echo "[ERR] 指纹端到端自检 fprintd-list 失败，立即回滚保护指纹！" >&2
    cat "${TMPDIR_WORK}/fprintd_list.log" >&2 || true
    rollback_all
    exit 1
  fi
  if [[ -n "$CUR_FP" ]]; then
    journalctl -q --no-pager --after-cursor="$CUR_FP" -u fprintd.service 2>/dev/null > "${TMPDIR_WORK}/fp_check.log" || true
    if grep -q 'service=-99' "${TMPDIR_WORK}/fp_check.log"; then
      echo "[ERR] 检测到 fprintd 未命中常驻进程 (service=-99)，立即回滚保护指纹！" >&2
      tail -n 15 "${TMPDIR_WORK}/fp_check.log" >&2 || true
      rollback_all
      exit 1
    fi
  fi
  echo "  [OK] 指纹端到端自检通过 (fprintd-list ${TARGET_USER} OK, 同 inode 常驻复用无 service=-99)!"
else
  echo "  [OK] gf3626-qtee-resident 与 fprintd 均已就绪"
fi
journalctl -u gf3626-qtee-resident.service -n 6 --no-pager 2>&1 || true

echo "==> 2. 读取运行中 Android 容器真实版本与安全补丁日期 (纯数字, 零隐私)"
HAVE_REAL_VER=0
OS_VER=""
OS_PL=""
VEN_PL=""
SYS_PID="$(find_system_server_pid)"
if [[ -n "$SYS_PID" ]] && command -v nsenter >/dev/null 2>&1; then
  REL="$(nsenter -t "$SYS_PID" -m -u -i -n -p -- /system/bin/getprop ro.build.version.release 2>/dev/null | tr -dc '0-9.' || true)"
  SP="$(nsenter -t "$SYS_PID" -m -u -i -n -p -- /system/bin/getprop ro.build.version.security_patch 2>/dev/null | tr -dc '0-9-' || true)"
  VSP="$(nsenter -t "$SYS_PID" -m -u -i -n -p -- /system/bin/getprop ro.vendor.build.security_patch 2>/dev/null | tr -dc '0-9-' || true)"
  if [[ "$REL" =~ ^([0-9]+)(\.([0-9]+))?(\.([0-9]+))?$ ]]; then
    MAJ="${BASH_REMATCH[1]}"
    MIN="${BASH_REMATCH[3]:-0}"
    SUB="${BASH_REMATCH[5]:-0}"
    OS_VER="$((10#${MAJ} * 10000 + 10#${MIN} * 100 + 10#${SUB}))"
  fi
  if [[ "$SP" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]]; then
    OS_PL="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    VEN_PL="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  fi
  if [[ "$VSP" =~ ^([0-9]{4})-([0-9]{2})-([0-9]{2})$ ]]; then
    VEN_PL="${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  fi
  if [[ -n "$OS_VER" && "$OS_VER" -gt 0 && -n "$OS_PL" && -n "$VEN_PL" ]]; then
    HAVE_REAL_VER=1
  fi
fi

if [[ "$HAVE_REAL_VER" -eq 1 ]]; then
  echo "  已读取真实 Android 版本 (pid=${SYS_PID}): os_version=${OS_VER} os_patchlevel=${OS_PL} vendor_patchlevel=${VEN_PL}"
else
  echo "  [提示] 未读取到运行中的 Android 容器版本 (sys_pid=${SYS_PID:-none})，将仅执行只读 --probe-only（绝不向 QTEE 锁入猜测版本）"
fi

echo "==> 3. 执行真机硬件 TEE 5 步全量验证 (绝不写 persist / 绝不写 RPMB / 绝不碰 Slot B)"
systemctl stop qcom-keymint.service qcom-keymint.socket 2>/dev/null || true
CUR_ST="$(journalctl -q -n 1 --show-cursor 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1 || true)"
set +e
if [[ "$HAVE_REAL_VER" -eq 1 ]]; then
  "$INSTALL_BIN" --selftest \
    --os-version "$OS_VER" \
    --os-patchlevel "$OS_PL" \
    --vendor-patchlevel "$VEN_PL" 2>&1 | tee "${TMPDIR_WORK}/selftest.log"
  TEST_RC="${PIPESTATUS[0]}"
else
  "$INSTALL_BIN" --probe-only 2>&1 | tee "${TMPDIR_WORK}/selftest.log"
  TEST_RC="${PIPESTATUS[0]}"
fi
set -e

if [[ "$TEST_RC" -ne 0 ]]; then
  echo "[WARN] 硬件 TEE 验证未通过 (rc=${TEST_RC})，正在全量回滚，系统保持原安全状态！"
  echo "--- 自检期间 gf3626-storage (0x7000) 日志 ---"
  if [[ -n "$CUR_ST" ]]; then
    journalctl -q --no-pager --after-cursor="$CUR_ST" 2>/dev/null | grep -E 'gf3626-storage' > "${TMPDIR_WORK}/gf_fail.log" || true
  else
    journalctl -q --no-pager --since "60 seconds ago" 2>/dev/null | grep -E 'gf3626-storage' > "${TMPDIR_WORK}/gf_fail.log" || true
  fi
  tail -n 30 "${TMPDIR_WORK}/gf_fail.log"
  rollback_all
  exit 1
fi
if [[ "$HAVE_REAL_VER" -eq 1 ]]; then
  echo "  [OK] 真机硬件 TEE 5 步全量自检全部通过！"
else
  echo "  [OK] 真机硬件 TEE 只读探测通过（正式版本配置将由重启后的 Droidloom SetHalInfo 完成）！"
fi

echo "==> 4. 持久化启用只读 persist 挂载、安装 qcom-keymint drop-in 并启动 /run/keymint/worker.sock"
systemctl enable run-bixi_persist_ro.mount

install -d -m 0755 /etc/systemd/system/qcom-keymint.socket.d
cat > "$DROPIN_KM_SOCK" <<'EOF'
[Unit]
Description=Xiaomi bixi SM8750 QTI KeyMint V3 + Google RKP V3 host proxy socket
Before=droidloomd.service phonewave-droidloom.service
EOF

install -d -m 0755 /etc/systemd/system/qcom-keymint.service.d
cat > "$DROPIN_KM_SVC" <<'EOF'
[Unit]
Description=Xiaomi bixi SM8750 QTI KeyMint V3 + Google RKP V3 host proxy daemon
After=run-bixi_persist_ro.mount gf3626-qtee-resident.service
Wants=run-bixi_persist_ro.mount gf3626-qtee-resident.service
Before=droidloomd.service phonewave-droidloom.service

[Service]
ExecStart=
ExecStart=/usr/local/lib/bixi-keymint/qcom-qti-keymintd
EOF

DROIDLOOMD_DROPIN_CHANGED=0
if systemctl cat droidloomd.service >/dev/null 2>&1; then
  if [[ -f "$DROPIN_DL" ]] && grep -q '^DelegateControllers=' "$DROPIN_DL" 2>/dev/null; then
    rm -f "$DROPIN_DL"
    systemctl daemon-reload
    DROIDLOOMD_DROPIN_CHANGED=1
  fi
  if grep -qw cpuset /sys/fs/cgroup/cgroup.controllers 2>/dev/null; then
    CUR_DELEGATE="$(systemctl show -p Delegate --value droidloomd.service 2>/dev/null || true)"
    CUR_CTRLS="$(systemctl show -p DelegateControllers --value droidloomd.service 2>/dev/null || true)"
    if [[ "$CUR_DELEGATE" == "yes" && -n "$CUR_CTRLS" && " ${CUR_CTRLS} " != *" cpuset "* ]]; then
      install -d -m 0755 /etc/systemd/system/droidloomd.service.d
      cat > "$DROPIN_DL" <<EOF
[Service]
Delegate=${CUR_CTRLS} cpuset
EOF
      DROIDLOOMD_DROPIN_CHANGED=1
      echo "  已追加 droidloomd.service cpuset cgroup 委派 (Delegate=${CUR_CTRLS} cpuset)"
    fi
  fi
fi

systemctl daemon-reload
systemctl enable --now qcom-keymint.socket
sleep 1
ls -la /run/keymint/worker.sock
echo "  qcom-keymint.socket=$(systemctl is-active qcom-keymint.socket 2>/dev/null || true)"

echo "==> 5. 重启 Droidloom 容器接入真实宿主机 QTEE KeyMint V3 + Google RKP V3"
DL_RESTART_OK=0
if command -v droidloomctl >/dev/null 2>&1 && [[ -n "$USER_BUS_SOCK" ]]; then
  RESTART_MODE_ARGS=()
  if [[ ! -f "${USER_RUNTIME_DIR}/droidloom/session.env" ]] && \
     systemctl cat phonewave-droidloom.service >/dev/null 2>&1; then
    RESTART_MODE_ARGS=(--mode mobile)
  fi

  set +e
  if [[ "$DROIDLOOMD_DROPIN_CHANGED" -eq 1 ]] && systemctl is-active --quiet droidloomd.service 2>/dev/null; then
    run_as_user droidloomctl stop || true
    systemctl restart droidloomd.service || true
    sleep 1
  fi
  run_as_user timeout 120 droidloomctl restart "${RESTART_MODE_ARGS[@]}"
  DL_RC=$?
  set -e

  if [[ "$DL_RC" -eq 0 ]]; then
    DL_RESTART_OK=1
    echo "  等待 RKP 后台初始化 (10 秒)..."
    sleep 10
    run_as_user droidloomctl status || true
  else
    echo "  [WARN] Droidloom 启动超时或失败 (rc=${DL_RC})，正在检查 keystore2 日志并自动回滚保护容器..."
    run_as_user droidloomctl logs -n 200 2>/dev/null | grep -iE "keystore2|keymint|Terminating|fatal|rkp" > "${TMPDIR_WORK}/dl_fail.log" || true
    tail -n 25 "${TMPDIR_WORK}/dl_fail.log" || true
    rollback_all
    systemctl restart droidloomd.service 2>/dev/null || true
    run_as_user timeout 60 droidloomctl start --mode mobile || true
    exit 1
  fi
else
  echo "  [提示] 当前会话缺少用户级 D-Bus/Wayland 环境 (bus=${USER_BUS_SOCK:-none})，请以桌面用户手动执行: droidloomctl restart"
fi

echo "==> 6. 实时安全级别、Google RKP 与指纹共存验收日志 (已自动脱敏)"
echo "--- 宿主机 qcom-keymint.socket / service 日志 ---"
systemctl status qcom-keymint.socket qcom-keymint.service --no-pager -l > "${TMPDIR_WORK}/km_status.log" 2>&1 || true
head -n 30 "${TMPDIR_WORK}/km_status.log"
journalctl -u qcom-keymint.service -n 40 --no-pager 2>&1 || true

if command -v droidloomctl >/dev/null 2>&1 && [[ -n "$USER_BUS_SOCK" ]]; then
  echo "--- 容器内 KeyMint & RKP 接入日志 (droidloomctl logs -n 2000, 已脱敏) ---"
  run_as_user droidloomctl logs -n 2000 2>/dev/null | \
    grep -iE "keymint|rkpd|RkpdServerInterface|RemoteProvisioning|Host KeyMint|SetHalVersion|SetHalInfo|android\.hardware\.security|keystore2" | \
    grep -viE "android_id|gsf|imsi|imei|iccid|serial|token=|mac_address" > "${TMPDIR_WORK}/dl_rkp.log" || true
  tail -n 55 "${TMPDIR_WORK}/dl_rkp.log"
fi

NEW_SYS_PID="$(find_system_server_pid)"
if [[ -n "$NEW_SYS_PID" ]] && command -v nsenter >/dev/null 2>&1; then
  echo "--- 容器内 RKP HAL dumpsys 状态 (pid=${NEW_SYS_PID}, 已脱敏) ---"
  nsenter -t "$NEW_SYS_PID" -m -u -i -n -p -- /system/bin/dumpsys android.hardware.security.rkp.IRemotelyProvisionedComponent/default 2>/dev/null | \
    grep -viE "android_id|gsf|imsi|imei|iccid|serial|token=" > "${TMPDIR_WORK}/rkp_dump.log" || true
  head -n 25 "${TMPDIR_WORK}/rkp_dump.log"
fi

STEINER_AFTER="$(sha256sum /usr/bin/steinerd 2>/dev/null | awk '{print substr($1,1,12)}' || echo missing)"
BRAUN_AFTER="$(sha256sum /usr/bin/braun 2>/dev/null | awk '{print substr($1,1,12)}' || echo missing)"
GF_FINAL="$(systemctl is-active gf3626-qtee-resident.service 2>/dev/null || true)"
FP_FINAL="$(systemctl is-active fprintd.service 2>/dev/null || true)"
PERSIST_FINAL="$(findmnt -rn -o OPTIONS "$PERSIST_RO_DIR" 2>/dev/null | head -n 1 || true)"
echo "==> 7. 完好性校验: steinerd=${STEINER_BEFORE}->${STEINER_AFTER} braun=${BRAUN_BEFORE}->${BRAUN_AFTER} gf3626=${GF_FINAL} fprintd=${FP_FINAL} persist_ro=${PERSIST_FINAL} dl_restart=${DL_RESTART_OK}"
echo "==> 部署与验收脚本执行完毕！"
