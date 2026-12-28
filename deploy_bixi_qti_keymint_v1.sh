#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-2.1-or-later
# Dual-boot safe SM8750 QTI KeyMint V3 + RKP V3 host proxy deployment & verification for Xiaomi MIX Flip 2 (bixi).
# Strictly read-only with respect to Slot B / RPMB; never touches pacman-managed binaries, steinerd_v5, or braun_v44.
set -euo pipefail

BIN_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2/qcom_qti_keymintd_v1"
BIN_SHA256="38715735f38730a0bf518a28d6c72947fdf26520e9b23f3d0d285224a34c3fbd"
INSTALL_DIR="/usr/local/lib/bixi-keymint"
INSTALL_BIN="${INSTALL_DIR}/qcom-qti-keymintd"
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

TMPDIR_WORK="$(mktemp -d /tmp/bixi-qti-km-deploy.XXXXXX)"
MNT_RO=""
cleanup() {
  if [[ -n "${MNT_RO:-}" ]] && mountpoint -q "$MNT_RO" 2>/dev/null; then
    umount "$MNT_RO" 2>/dev/null || true
  fi
  rm -rf "$TMPDIR_WORK"
}
trap cleanup EXIT

echo "==> 1. 下载并校验静态 aarch64 代理 qcom_qti_keymintd_v1"
curl -fsSL --retry 3 "$BIN_URL" -o "${TMPDIR_WORK}/qcom_qti_keymintd_v1"
GOT_SHA="$(sha256sum "${TMPDIR_WORK}/qcom_qti_keymintd_v1" | awk '{print $1}')"
if [[ "$GOT_SHA" != "$BIN_SHA256" ]]; then
  echo "[ERR] SHA-256 校验失败: got=${GOT_SHA} want=${BIN_SHA256}" >&2
  exit 1
fi
echo "  [校验通过] qcom_qti_keymintd_v1 (${GOT_SHA:0:12}...)"

HAD_PREV_BIN=0
if [[ -f "$INSTALL_BIN" ]]; then
  cp -a "$INSTALL_BIN" "${TMPDIR_WORK}/prev_bin"
  HAD_PREV_BIN=1
fi
install -d -m 0755 "$INSTALL_DIR"
install -m 0755 -o root -g root "${TMPDIR_WORK}/qcom_qti_keymintd_v1" "${INSTALL_BIN}.new"
mv -f "${INSTALL_BIN}.new" "$INSTALL_BIN"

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

WAS_SOCK_ACTIVE=0
if systemctl is-active --quiet qcom-keymint.socket 2>/dev/null; then
  WAS_SOCK_ACTIVE=1
fi

echo "==> 3. 执行真机硬件 TEE 验证 (绝不碰 Slot B/RPMB)"
systemctl stop qcom-keymint.service qcom-keymint.socket 2>/dev/null || true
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
  echo "[WARN] 硬件 TEE 验证未通过 (rc=${TEST_RC})，正在回滚并中止启用服务，系统保持原安全状态！"
  if [[ "$HAD_PREV_BIN" -eq 1 ]]; then
    mv -f "${TMPDIR_WORK}/prev_bin" "$INSTALL_BIN"
  else
    rm -f "$INSTALL_BIN"
  fi
  if [[ "$WAS_SOCK_ACTIVE" -eq 1 ]]; then
    systemctl start qcom-keymint.socket 2>/dev/null || true
  fi
  echo "--- 自检只读诊断 (绝不写入任何分区) ---"
  ps -ef | grep -iE "tee|qsee|goodix|keymint|secure-storage" | grep -v grep || true
  echo "--- 自检期间 QTEE 0x7000/gf3626-storage 回调线索 (最近 60 秒) ---"
  journalctl --since "60 seconds ago" --no-pager 2>/dev/null | grep -iE "gf3626-storage|qcomtee|listener|denied" | tail -n 25 || true
  if grep -q "RpcGenerateCertificateV2Request" "${TMPDIR_WORK}/selftest.log"; then
    echo "--- 仅在 CSRv2 未命中时只读检查 vendor_a libkeymaster_portable.so 线索 ---"
    if [[ -b /dev/mapper/vendor_a ]]; then
      MNT_RO="${TMPDIR_WORK}/vendor_ro"
      mkdir -p "$MNT_RO"
      if mount -o ro /dev/mapper/vendor_a "$MNT_RO" 2>/dev/null; then
        if [[ -f "${MNT_RO}/lib64/libkeymaster_portable.so" ]]; then
          if command -v nm >/dev/null 2>&1; then
            nm -D "${MNT_RO}/lib64/libkeymaster_portable.so" 2>/dev/null | grep -i "validateAndExtractPubKeys" || true
          fi
          strings "${MNT_RO}/lib64/libkeymaster_portable.so" 2>/dev/null | grep -iE "validateAndExtract|mac|tag|cose|pubkey" | head -n 25 || true
        fi
        umount "$MNT_RO" 2>/dev/null || true
      fi
    fi
  fi
  exit 1
fi
if [[ "$HAVE_REAL_VER" -eq 1 ]]; then
  echo "  [OK] 真机硬件 TEE 全量自检全部通过！"
else
  echo "  [OK] 真机硬件 TEE 只读探测通过（正式版本配置将由重启后的 Droidloom SetHalInfo 完成）！"
fi

echo "==> 4. 安装无侵入 systemd drop-in 并启动 /run/keymint/worker.sock"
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
Before=droidloomd.service phonewave-droidloom.service

[Service]
ExecStart=
ExecStart=/usr/local/lib/bixi-keymint/qcom-qti-keymintd
EOF

DROIDLOOMD_DROPIN_CHANGED=0
if systemctl list-unit-files droidloomd.service 2>/dev/null | grep -q '^droidloomd\.service'; then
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

echo "==> 5. 重启 Droidloom 容器接入真实宿主机 QTEE KeyMint + RKP"
DL_RESTART_OK=0
if command -v droidloomctl >/dev/null 2>&1 && [[ -n "$USER_BUS_SOCK" ]]; then
  RESTART_MODE_ARGS=()
  if [[ ! -f "${USER_RUNTIME_DIR}/droidloom/session.env" ]] && \
     systemctl list-unit-files phonewave-droidloom.service 2>/dev/null | grep -q '^phonewave-droidloom\.service'; then
    RESTART_MODE_ARGS=(--mode mobile)
  fi

  set +e
  if [[ "$DROIDLOOMD_DROPIN_CHANGED" -eq 1 ]] && systemctl is-active --quiet droidloomd.service 2>/dev/null; then
    run_as_user droidloomctl stop || true
    systemctl restart droidloomd.service || true
    sleep 1
  fi
  run_as_user droidloomctl restart "${RESTART_MODE_ARGS[@]}"
  DL_RC=$?
  set -e

  if [[ "$DL_RC" -eq 0 ]]; then
    DL_RESTART_OK=1
    echo "  等待 RKP 后台初始化 (10 秒)..."
    sleep 10
    run_as_user droidloomctl status || true
  else
    echo "  [WARN] 自动重启 Droidloom 返回 rc=${DL_RC}（请勿慌，socket 已就绪；可稍后手动执行: droidloomctl restart）"
  fi
else
  echo "  [提示] 当前会话缺少用户级 D-Bus/Wayland 环境 (bus=${USER_BUS_SOCK:-none})，请以桌面用户手动执行: droidloomctl restart"
fi

echo "==> 6. 实时安全级别与 Google RKP 验收日志 (已自动脱敏)"
echo "--- 宿主机 qcom-keymint.socket / service 日志 ---"
systemctl status qcom-keymint.socket qcom-keymint.service --no-pager -l 2>&1 | head -n 30 || true
journalctl -u qcom-keymint.service -n 40 --no-pager 2>&1 || true

if command -v droidloomctl >/dev/null 2>&1 && [[ -n "$USER_BUS_SOCK" ]]; then
  echo "--- 容器内 KeyMint & RKP 接入日志 (droidloomctl logs -n 2000, 已脱敏) ---"
  run_as_user droidloomctl logs -n 2000 2>/dev/null | \
    grep -iE "keymint|rkpd|RkpdServerInterface|RemoteProvisioning|Host KeyMint|SetHalVersion|SetHalInfo|android\.hardware\.security" | \
    grep -viE "android_id|gsf|imsi|imei|iccid|serial|token=|mac_address" | tail -n 55 || true
fi

NEW_SYS_PID="$(find_system_server_pid)"
if [[ -n "$NEW_SYS_PID" ]] && command -v nsenter >/dev/null 2>&1; then
  echo "--- 容器内 RKP HAL dumpsys 状态 (pid=${NEW_SYS_PID}, 已脱敏) ---"
  nsenter -t "$NEW_SYS_PID" -m -u -i -n -p -- /system/bin/dumpsys android.hardware.security.rkp.IRemotelyProvisionedComponent/default 2>/dev/null | \
    grep -viE "android_id|gsf|imsi|imei|iccid|serial|token=" | head -n 25 || true
fi

STEINER_AFTER="$(sha256sum /usr/bin/steinerd 2>/dev/null | awk '{print substr($1,1,12)}' || echo missing)"
BRAUN_AFTER="$(sha256sum /usr/bin/braun 2>/dev/null | awk '{print substr($1,1,12)}' || echo missing)"
echo "==> 7. 完好性校验: steinerd=${STEINER_BEFORE}->${STEINER_AFTER} braun=${BRAUN_BEFORE}->${BRAUN_AFTER} dl_restart=${DL_RESTART_OK}"
echo "==> 部署与验收脚本执行完毕！"
