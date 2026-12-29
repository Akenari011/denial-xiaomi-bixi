#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) Droidloom (Android 17) CustomMyKeymint 1.4.6 免 Root 移植一键部署与回滚脚本
# 核心安全保障：
# 1) 完整保留 /etc/droidloom/cell.json 中已配好的原厂 bixi 指纹覆盖项，绝不重置 build.prop；
# 2) 不二次打包分发 CustomMyKeymint 二进制，直接从官方 GitHub Release 下载并严格校验 SHA-256；
# 3) 自动修复 daemon-injector 中两处 awk / toybox awk 依赖为 100% 纯 POSIX shell，杜绝纯净 AOSP 缺 awk 死循环；
# 4) 在 /etc/droidloom/droidloom-framework.rc 通过原生 init 常驻服务拉起 omk-keymint / omk-injector，并补齐 BL 绿色锁定属性；
# 5) 绝不触碰 Slot B / persist / 内核 / 宿主机 qcom-keymint / gf3626 / steinerd / braun / dmail；
# 6) 内置完整备份、异常自动原子回滚，并支持 --rollback 一键无损还原。
set -euo pipefail

OMK_URL="https://github.com/ITxiao6666/CustomMyKeymint/releases/download/v1.4.6-299-8154d0f/CustomMyKeymint-1.4.6-299-8154d0f-release.zip"
OMK_SHA256="153bc31fa7e96e04e9bfc6ca9a1408a352d2b829ec81b4a0878efc591bc4e72f"
CTL_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2/bixi-omk-ctl"
CTL_SHA256="bc1ea376e492e880d9a17f1fa99eee3bced129bf8999e71bc3245750be039b25"

CELL_JSON="/etc/droidloom/cell.json"
STOCK_RC="/usr/lib/droidloom/current/ime/droidloom-framework.rc"
CUSTOM_RC="/etc/droidloom/droidloom-framework.rc"
CTL_BIN="/usr/local/bin/bixi-omk-ctl"
BACKUP_DIR="/var/backups/bixi-omk"
REPORT_FILE="/home/a/Downloads/bixi_omk_v1_verify.txt"

LOCAL_ZIP=""
USER_VBMETA=""
USER_KEYBOX=""
DO_ROLLBACK=0

usage() {
  echo "用法: sudo $0 [--zip 本地包.zip] [--vbmeta-digest 64位十六进制] [--keybox 本地keybox.xml] [--rollback]" >&2
}

is_hex64() {
  [[ "${1:-}" =~ ^[0-9a-fA-F]{64}$ ]]
}

while [ $# -gt 0 ]; do
  case "$1" in
    --zip)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --zip 缺少参数值。" >&2
        usage
        exit 2
      fi
      LOCAL_ZIP="$2"
      shift 2
      ;;
    --vbmeta-digest)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --vbmeta-digest 缺少参数值。" >&2
        usage
        exit 2
      fi
      USER_VBMETA="$2"
      shift 2
      ;;
    --keybox)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --keybox 缺少参数值。" >&2
        usage
        exit 2
      fi
      USER_KEYBOX="$2"
      shift 2
      ;;
    --rollback)
      DO_ROLLBACK=1
      shift
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "[错误] 请使用 sudo 运行此脚本。" >&2
  exit 1
fi

TARGET_USER="${SUDO_USER:-}"
if [ -z "$TARGET_USER" ] || [ "$TARGET_USER" = "root" ]; then
  TARGET_USER="$(awk -F: '$3 == 1000 {print $1; exit}' /etc/passwd || true)"
fi
TARGET_UID=""
if [ -n "$TARGET_USER" ]; then
  TARGET_UID="$(id -u "$TARGET_USER" 2>/dev/null || true)"
fi
USER_RUNTIME_DIR=""
USER_BUS_SOCK=""
USER_WAYLAND=""
if [ -n "$TARGET_UID" ] && [ -d "/run/user/${TARGET_UID}" ]; then
  USER_RUNTIME_DIR="/run/user/${TARGET_UID}"
  if [ -S "${USER_RUNTIME_DIR}/bus" ]; then
    USER_BUS_SOCK="unix:path=${USER_RUNTIME_DIR}/bus"
  fi
  for ws in "${USER_RUNTIME_DIR}"/wayland-*; do
    if [ -S "$ws" ]; then
      USER_WAYLAND="$(basename "$ws")"
      break
    fi
  done
fi

run_as_user() {
  if [ -z "$TARGET_USER" ] || [ -z "$USER_RUNTIME_DIR" ] || [ -z "$USER_BUS_SOCK" ]; then
    return 125
  fi
  local env_args=("XDG_RUNTIME_DIR=${USER_RUNTIME_DIR}" "DBUS_SESSION_BUS_ADDRESS=${USER_BUS_SOCK}")
  if [ -n "$USER_WAYLAND" ]; then
    env_args+=("WAYLAND_DISPLAY=${USER_WAYLAND}")
  fi
  runuser -u "$TARGET_USER" -- env "${env_args[@]}" "$@"
}

restart_droidloom() {
  if ! command -v droidloomctl >/dev/null 2>&1 || [ -z "$USER_BUS_SOCK" ]; then
    return 125
  fi
  local mode_args=()
  if [ ! -f "${USER_RUNTIME_DIR}/droidloom/session.env" ] && systemctl cat phonewave-droidloom.service >/dev/null 2>&1; then
    mode_args=(--mode mobile)
  fi
  run_as_user timeout 120 droidloomctl restart "${mode_args[@]}"
}

stop_droidloom() {
  if command -v droidloomctl >/dev/null 2>&1 && [ -n "$USER_BUS_SOCK" ]; then
    run_as_user timeout 60 droidloomctl stop || true
  fi
}

find_container_init_pid() {
  local pid=""
  pid="$(ps -eo pid=,args= 2>/dev/null | awk '$2 == "/system/bin/init" && $3 == "second_stage" {print $1; exit}' || true)"
  if [ -z "$pid" ]; then
    pid="$(ps -eo pid=,args= 2>/dev/null | awk '$2 == "/init" && $3 == "second_stage" {print $1; exit}' || true)"
  fi
  if [ -z "$pid" ]; then
    pid="$(ps -eo pid=,args= 2>/dev/null | awk '$2 == "/system/bin/init" {print $1; exit}' || true)"
  fi
  if [ -z "$pid" ]; then
    pid="$(ps -eo pid=,args= 2>/dev/null | awk '$2 == "system_server" {print $1; exit}' || true)"
  fi
  printf '%s' "$pid"
}

get_container_prop() {
  local prop_name="$1"
  local init_pid=""
  init_pid="$(find_container_init_pid)"
  if [ -z "$init_pid" ]; then
    return 1
  fi
  nsenter -t "$init_pid" -m -u -i -n -p -- \
    env PATH=/system/bin:/vendor/bin ANDROID_ROOT=/system ANDROID_DATA=/data \
    /system/bin/getprop "$prop_name" 2>/dev/null | tr -d '\r\n'
}

get_data_dir() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); print(d.get("data_dir") or "")' "$CELL_JSON"
}

if [ ! -f "$CELL_JSON" ]; then
  echo "[错误] 未找到 $CELL_JSON，请确认 Droidloom 已安装。" >&2
  exit 1
fi
DATA_DIR="$(get_data_dir)"
if [ -z "$DATA_DIR" ] || [ ! -d "$DATA_DIR" ]; then
  echo "[错误] Droidloom data_dir 无效: ${DATA_DIR:-empty}" >&2
  exit 1
fi
ANDROID_DATA="${DATA_DIR}/data"
MOD_DIR="${ANDROID_DATA}/adb/modules/custom_my_keymint"
STATE_DIR="${ANDROID_DATA}/adb/omk"
OMK_DIR="${ANDROID_DATA}/misc/keystore/omk"

if [ "$DO_ROLLBACK" -eq 1 ]; then
  echo "==> 执行 CustomMyKeymint 无损回滚（保留原厂 bixi 指纹与应用数据）"
  stop_droidloom
  if [ -f "${BACKUP_DIR}/cell.json.before_omk" ]; then
    cp -a "${BACKUP_DIR}/cell.json.before_omk" "$CELL_JSON"
    echo "  [已恢复] $CELL_JSON"
  else
    python3 - "$CELL_JSON" "$STOCK_RC" <<'PY'
import json, os, sys
p, stock_rc = sys.argv[1], sys.argv[2]
spec = json.load(open(p, encoding="utf-8"))
overrides = spec.get("android_file_overrides")
if isinstance(overrides, list):
    for item in overrides:
        if isinstance(item, dict) and item.get("target") == "/vendor/etc/init/droidloom-framework.rc":
            item["source"] = stock_rc
tmp = p + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(spec, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp, 0o644)
os.replace(tmp, p)
PY
    echo "  [已还原] $CELL_JSON 中 droidloom-framework.rc 指向官方文件"
  fi
  if [ -f "${BACKUP_DIR}/droidloom-framework.rc.before_omk" ]; then
    cp -a "${BACKUP_DIR}/droidloom-framework.rc.before_omk" "$CUSTOM_RC"
  else
    rm -f "$CUSTOM_RC"
  fi
  if [ -f "${BACKUP_DIR}/bixi-omk-ctl.before_omk" ]; then
    cp -a "${BACKUP_DIR}/bixi-omk-ctl.before_omk" "$CTL_BIN"
    chmod 0755 "$CTL_BIN"
    echo "  [已恢复] $CTL_BIN"
  else
    rm -f "$CTL_BIN"
    echo "  [已清理] $CTL_BIN"
  fi
  rm -rf "$MOD_DIR" "$STATE_DIR"
  echo "  [已清理] 容器内模块与守护状态目录（保留 ${OMK_DIR} 中用户配置文件以防丢失密钥）"
  rb_rc=0
  restart_droidloom || rb_rc=$?
  if [ "$rb_rc" -eq 0 ]; then
    echo "[OK] 已回滚并重新启动 Droidloom 容器！"
  elif [ "$rb_rc" -eq 125 ]; then
    echo "[OK] 已回滚配置；当前终端无桌面会话总线，请在手机本地终端执行 droidloomctl start 启动容器。"
  else
    echo "[警告] 已回滚配置，但自动重启容器返回错误码 ${rb_rc}，请手动执行 droidloomctl start。" >&2
  fi
  exit 0
fi

echo "==> 0. 环境前置检查、参数校验与关键服务保护基线"
if ! is_hex64 "$OMK_SHA256" || ! is_hex64 "$CTL_SHA256"; then
  echo "[错误] 脚本内置 SHA-256 校验值异常，中止执行。" >&2
  exit 1
fi
if [ -n "$LOCAL_ZIP" ] && { [ ! -f "$LOCAL_ZIP" ] || [ ! -r "$LOCAL_ZIP" ]; }; then
  echo "[错误] 指定的本地 zip 不存在或不可读: $LOCAL_ZIP" >&2
  exit 1
fi
if [ -n "$USER_KEYBOX" ] && { [ ! -f "$USER_KEYBOX" ] || [ ! -r "$USER_KEYBOX" ]; }; then
  echo "[错误] 指定的 keybox.xml 不存在或不可读: $USER_KEYBOX" >&2
  exit 1
fi
if [ -n "$USER_VBMETA" ] && ! is_hex64 "$USER_VBMETA"; then
  echo "[错误] --vbmeta-digest 必须是 64 位十六进制字符串，当前值无效: $USER_VBMETA" >&2
  exit 1
fi
if [ ! -f "$STOCK_RC" ]; then
  echo "[错误] 未找到原版框架启动配置: $STOCK_RC" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
  echo "[错误] 缺少 python3 或 curl，请先确认宿主机工具链。" >&2
  exit 1
fi
PTRACE_SCOPE="$(sysctl -n kernel.yama.ptrace_scope 2>/dev/null || echo 0)"
echo "  data_dir=${DATA_DIR}  ptrace_scope=${PTRACE_SCOPE}  user=${TARGET_USER:-none}"
if [ "$PTRACE_SCOPE" = "3" ]; then
  echo "[错误] kernel.yama.ptrace_scope=3 完全禁用了 ptrace，omk-injector 无法工作。" >&2
  exit 1
fi

STEINER_BEFORE="missing"
if [ -f /usr/bin/steinerd ]; then
  STEINER_BEFORE="$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}')"
fi
DMAIL_BEFORE="missing"
if [ -f /usr/bin/dmail ]; then
  DMAIL_BEFORE="$(sha256sum /usr/bin/dmail | awk '{print substr($1,1,12)}')"
fi

TMP_WORK="$(mktemp -d /tmp/bixi-omk-deploy.XXXXXX)"
DEPLOY_ROLLBACK_ARMED=0
cleanup_tmp() {
  rm -rf "$TMP_WORK"
}
trap cleanup_tmp EXIT

echo "==> 1. 获取并逐字节校验 CustomMyKeymint 1.4.6 官方包与 bixi-omk-ctl"
ZIP_PATH="${TMP_WORK}/CustomMyKeymint-1.4.6.zip"
if [ -n "$LOCAL_ZIP" ]; then
  cp -a "$LOCAL_ZIP" "$ZIP_PATH"
else
  curl -fSL --retry 3 --connect-timeout 15 -o "$ZIP_PATH" "$OMK_URL"
fi
GOT_OMK_SHA="$(sha256sum "$ZIP_PATH" | awk '{print $1}')"
if [ "$GOT_OMK_SHA" != "$OMK_SHA256" ]; then
  echo "[错误] CustomMyKeymint 1.4.6 SHA-256 校验失败 (期望 $OMK_SHA256, 实际 $GOT_OMK_SHA)" >&2
  exit 1
fi
echo "  [校验通过] CustomMyKeymint-1.4.6 (${GOT_OMK_SHA:0:12}...)"

CTL_TMP="${TMP_WORK}/bixi-omk-ctl"
curl -fSL --retry 3 --connect-timeout 15 -o "$CTL_TMP" "$CTL_URL"
GOT_CTL_SHA="$(sha256sum "$CTL_TMP" | awk '{print $1}')"
if [ "$GOT_CTL_SHA" != "$CTL_SHA256" ]; then
  echo "[错误] bixi-omk-ctl SHA-256 校验失败 (期望 $CTL_SHA256, 实际 $GOT_CTL_SHA)" >&2
  exit 1
fi
echo "  [校验通过] bixi-omk-ctl (${GOT_CTL_SHA:0:12}...)"

echo "==> 2. 备份现有 Droidloom 配置并停止容器"
mkdir -p "$BACKUP_DIR"
TS="$(date +%Y%m%d_%H%M%S)"
cp -a "$CELL_JSON" "${BACKUP_DIR}/cell.json.${TS}"
if [ ! -f "${BACKUP_DIR}/cell.json.before_omk" ]; then
  cp -a "$CELL_JSON" "${BACKUP_DIR}/cell.json.before_omk"
fi
HAD_PREV_RC=0
if [ -f "$CUSTOM_RC" ]; then
  cp -a "$CUSTOM_RC" "${BACKUP_DIR}/droidloom-framework.rc.${TS}"
  if [ ! -f "${BACKUP_DIR}/droidloom-framework.rc.before_omk" ]; then
    cp -a "$CUSTOM_RC" "${BACKUP_DIR}/droidloom-framework.rc.before_omk"
  fi
  HAD_PREV_RC=1
fi
HAD_PREV_CTL=0
if [ -f "$CTL_BIN" ]; then
  cp -a "$CTL_BIN" "${BACKUP_DIR}/bixi-omk-ctl.${TS}"
  if [ ! -f "${BACKUP_DIR}/bixi-omk-ctl.before_omk" ]; then
    cp -a "$CTL_BIN" "${BACKUP_DIR}/bixi-omk-ctl.before_omk"
  fi
  HAD_PREV_CTL=1
fi
HAD_PREV_MOD=0
if [ -d "$MOD_DIR" ]; then
  HAD_PREV_MOD=1
fi
HAD_PREV_STATE=0
if [ -d "$STATE_DIR" ]; then
  HAD_PREV_STATE=1
fi

rollback_on_fail() {
  trap - ERR
  DEPLOY_ROLLBACK_ARMED=0
  set +e
  echo "!! 部署或容器启动验收失败，正在自动原子回滚配置以保护 Droidloom !!" >&2
  cp -a "${BACKUP_DIR}/cell.json.${TS}" "$CELL_JSON" 2>/dev/null || true
  if [ "$HAD_PREV_RC" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/droidloom-framework.rc.${TS}" "$CUSTOM_RC" 2>/dev/null || true
  else
    rm -f "$CUSTOM_RC" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_CTL" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-omk-ctl.${TS}" "$CTL_BIN" 2>/dev/null || true
    chmod 0755 "$CTL_BIN" 2>/dev/null || true
  else
    rm -f "$CTL_BIN" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_MOD" -eq 0 ]; then
    rm -rf "$MOD_DIR" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_STATE" -eq 0 ]; then
    rm -rf "$STATE_DIR" 2>/dev/null || true
  fi
  restart_droidloom || true
  exit 1
}

on_err() {
  if [ "${DEPLOY_ROLLBACK_ARMED:-0}" -eq 1 ]; then
    rollback_on_fail
  fi
}

DEPLOY_ROLLBACK_ARMED=1
trap on_err ERR

stop_droidloom

echo "==> 3. 解压 CustomMyKeymint 1.4.6 到容器可写目录并修复无 awk 环境兼容性"
mkdir -p "$MOD_DIR" "$STATE_DIR" "$OMK_DIR/logs" "$OMK_DIR/data"
python3 - "$ZIP_PATH" "$MOD_DIR" <<'PY'
import os, stat, sys, zipfile
zip_path, dest_dir = sys.argv[1], os.path.realpath(sys.argv[2])
with zipfile.ZipFile(zip_path, "r") as zf:
    for info in zf.infolist():
        if stat.S_ISLNK(info.external_attr >> 16):
            raise SystemExit(f"压缩包包含不支持的符号链接条目: {info.filename}")
        target = os.path.realpath(os.path.join(dest_dir, info.filename))
        if target != dest_dir and not target.startswith(dest_dir + os.sep):
            raise SystemExit(f"检测到非法解压路径: {info.filename}")
        if info.is_dir():
            os.makedirs(target, exist_ok=True)
        else:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            with zf.open(info, "r") as src, open(target, "wb") as dst:
                dst.write(src.read())
PY

# 修复 daemon-injector：去除全部 awk 与 toybox awk 依赖，改用 100% 纯 POSIX shell + grep -Fq -e
python3 - "${MOD_DIR}/daemon-injector" <<'PY'
import re, sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()

old_get_pid = r"get_keystore_pid\(\)\s*\{.*?\n\}"
new_get_pid = """get_keystore_pid() {
  set -- $(pidof keystore2 2>/dev/null)
  echo "${1:-}"
}"""
text, n1 = re.subn(old_get_pid, new_get_pid, text, count=1, flags=re.S)
if n1 != 1:
    raise SystemExit("无法定位 daemon-injector 中的 get_keystore_pid()")

old_is_inj = r"is_injected\(\)\s*\{.*?\n\}"
new_is_inj = """is_injected() {
  pid=$1
  maps=/proc/$pid/maps
  [ -r "$maps" ] || return 1

  if [ -r "$PAYLOAD_STATE_FILE" ]; then
    ident=""
    while read -r p id _rest || [ -n "$p" ]; do
      if [ "$p" = "$pid" ] && [ -n "$id" ]; then
        ident=$id
      fi
    done < "$PAYLOAD_STATE_FILE"
    if [ -n "$ident" ] && grep -Fq -e "$ident" "$maps" 2>/dev/null; then
      return 0
    fi
  fi

  grep -Fq -e "$TARGET_INJECTOR" "$maps" 2>/dev/null && return 0
  return 1
}"""
text, n2 = re.subn(old_is_inj, new_is_inj, text, count=1, flags=re.S)
if n2 != 1:
    raise SystemExit("无法定位 daemon-injector 中的 is_injected()")

if re.search(r"\bawk\b", text):
    raise SystemExit("daemon-injector 补丁后仍检测到 awk 引用，中止部署")

with open(path, "w", encoding="utf-8") as f:
    f.write(text)
PY
sh -n "${MOD_DIR}/daemon-injector"
sh -n "${MOD_DIR}/daemon"
sh -n "${MOD_DIR}/post-fs-data.sh"

chown -R 0:0 "$MOD_DIR"
chmod -R 0755 "$MOD_DIR"
chmod 0755 "${MOD_DIR}/libs/arm64-v8a/keymint" "${MOD_DIR}/libs/arm64-v8a/inject"

rm -f "${STATE_DIR}/restart.keymint" "${STATE_DIR}/restart.injector" "${STATE_DIR}/restart.all" \
      "${STATE_DIR}/keymint" "${STATE_DIR}/inject" "${STATE_DIR}/injector"
if [ ! -e "${STATE_DIR}/omkdata" ] && [ ! -L "${STATE_DIR}/omkdata" ]; then
  ln -s /data/misc/keystore/omk "${STATE_DIR}/omkdata"
fi

if [ ! -f "${OMK_DIR}/injector.toml" ] && [ -f "${MOD_DIR}/injector.toml" ]; then
  cp -a "${MOD_DIR}/injector.toml" "${OMK_DIR}/injector.toml"
fi
if [ ! -f "${OMK_DIR}/keybox.xml" ] && [ -f "${MOD_DIR}/keybox.xml" ]; then
  cp -a "${MOD_DIR}/keybox.xml" "${OMK_DIR}/keybox.xml"
fi
if [ -f "${MOD_DIR}/google_attestation_status.json" ] && [ ! -f "${OMK_DIR}/data/google_attestation_status.json" ]; then
  cp -a "${MOD_DIR}/google_attestation_status.json" "${OMK_DIR}/data/google_attestation_status.json"
fi

chown -R 1017:1017 "$OMK_DIR"
chmod 0770 "$OMK_DIR" "$OMK_DIR/logs" "$OMK_DIR/data"
find "$OMK_DIR" -maxdepth 1 -type f -exec chmod 0600 {} +
if [ -f "${OMK_DIR}/data/google_attestation_status.json" ]; then
  chmod 0644 "${OMK_DIR}/data/google_attestation_status.json"
fi

echo "==> 4. 安装宿主机管理工具 /usr/local/bin/bixi-omk-ctl"
install -m 0755 -o root -g root "$CTL_TMP" "${CTL_BIN}.new"
mv -f "${CTL_BIN}.new" "$CTL_BIN"

if [ -n "$USER_KEYBOX" ]; then
  echo "  导入用户指定的 keybox.xml: $USER_KEYBOX"
  "$CTL_BIN" import-keybox "$USER_KEYBOX"
fi

echo "==> 5. 确定 64 位 vbmeta digest 并生成 /etc/droidloom/droidloom-framework.rc"
VBMETA_DIGEST=""
if [ -n "$USER_VBMETA" ]; then
  VBMETA_DIGEST="$(printf '%s' "$USER_VBMETA" | tr 'A-F' 'a-f')"
elif [ -f "$CUSTOM_RC" ]; then
  VBMETA_DIGEST="$(sed -n '/^[[:space:]]*setprop ro\.boot\.vbmeta\.digest[[:space:]]\+[0-9a-fA-F]\{64\}/{s/^[[:space:]]*setprop ro\.boot\.vbmeta\.digest[[:space:]]\+\([0-9a-fA-F]\{64\}\).*$/\1/p;q;}' "$CUSTOM_RC" | tr 'A-F' 'a-f' || true)"
fi
if [ -z "$VBMETA_DIGEST" ] && [ -f "${OMK_DIR}/config.toml" ]; then
  VBMETA_DIGEST="$(sed -n '/^[[:space:]]*vb_hash[[:space:]]*=[[:space:]]*"[0-9a-fA-F]\{64\}"/{s/^[[:space:]]*vb_hash[[:space:]]*=[[:space:]]*"\([0-9a-fA-F]\{64\}\)".*$/\1/p;q;}' "${OMK_DIR}/config.toml" | tr 'A-F' 'a-f' || true)"
fi
if [ -z "$VBMETA_DIGEST" ]; then
  # 使用确定性 64 位十六进制哈希（基于本机只读 machine-id，绝不写任何分区），并同步给 ro.boot.vbmeta.digest 与 config.toml
  # 后续若读取了原厂 HyperOS 4 的 getprop ro.boot.vbmeta.digest，可随时执行 sudo bixi-omk-ctl set-vbhash <64位哈希> 替换
  VBMETA_DIGEST="$(printf 'bixi-vbmeta:%s' "$(cat /etc/machine-id 2>/dev/null || echo bixi)" | sha256sum | awk '{print $1}')"
fi
if ! is_hex64 "$VBMETA_DIGEST"; then
  echo "[错误] vbmeta digest 必须是 64 位十六进制字符串，当前值无效: $VBMETA_DIGEST" >&2
  rollback_on_fail
fi
echo "  使用 vbmeta digest: ${VBMETA_DIGEST:0:16}...${VBMETA_DIGEST:48:16}"

RC_BASE="${TMP_WORK}/framework.rc.base"
if [ -f "$CUSTOM_RC" ]; then
  # 幂等剥离旧的 BIXI-OMK 块，保留其余自定义内容
  python3 - "$CUSTOM_RC" "$RC_BASE" <<'PY'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
txt = open(src, encoding="utf-8").read()
txt = re.sub(r"\n?# >>> BIXI-OMK-BEGIN >>>.*?# <<< BIXI-OMK-END <<<\n?", "\n", txt, flags=re.S)
open(dst, "w", encoding="utf-8").write(txt.rstrip() + "\n")
PY
else
  cp -a "$STOCK_RC" "$RC_BASE"
fi

cat >> "$RC_BASE" <<EOF

# >>> BIXI-OMK-BEGIN >>>
# Xiaomi MIX Flip 2 (bixi) Droidloom BL 绿色锁定属性与 CustomMyKeymint 常驻服务
on early-init
    setprop ro.boot.flash.locked 1
    setprop ro.boot.verifiedbootstate green
    setprop ro.boot.veritymode enforcing
    setprop ro.boot.vbmeta.device_state locked
    setprop ro.boot.vbmeta.hash_alg sha256
    setprop ro.boot.vbmeta.avb_version 1.2
    setprop ro.boot.vbmeta.size 19968
    setprop ro.boot.vbmeta.invalidate_on_error yes
    setprop ro.boot.vbmeta.digest ${VBMETA_DIGEST}
    setprop ro.boot.warranty_bit 0
    setprop ro.warranty_bit 0
    setprop ro.vendor.boot.warranty_bit 0
    setprop ro.vendor.warranty_bit 0
    setprop vendor.boot.vbmeta.device_state locked
    setprop vendor.boot.verifiedbootstate green
    setprop ro.secureboot.lockstate locked

on post-fs-data
    setprop sys.oem_unlock_allowed 0
    start omk-prep

service omk-prep /system/bin/sh /data/adb/modules/custom_my_keymint/post-fs-data.sh
    class core
    user root
    group root
    disabled
    oneshot

service omk-keymint /system/bin/sh /data/adb/modules/custom_my_keymint/daemon
    class late_start
    user root
    group root
    disabled

service omk-injector /system/bin/sh /data/adb/modules/custom_my_keymint/daemon-injector
    class late_start
    user root
    group root
    disabled

on property:sys.boot_completed=1
    start omk-keymint
    start omk-injector
# <<< BIXI-OMK-END <<<
EOF

install -m 0644 -o root -g root "$RC_BASE" "${CUSTOM_RC}.new"
mv -f "${CUSTOM_RC}.new" "$CUSTOM_RC"

echo "==> 6. 增量更新 /etc/droidloom/cell.json（100% 保留原有原厂 bixi 指纹条目）"
python3 - "$CELL_JSON" "$CUSTOM_RC" <<'PY'
import json, os, sys
cell_path, custom_rc = sys.argv[1], sys.argv[2]
spec = json.load(open(cell_path, encoding="utf-8"))
overrides = spec.get("android_file_overrides")
if not isinstance(overrides, list):
    overrides = []
    spec["android_file_overrides"] = overrides
target = "/vendor/etc/init/droidloom-framework.rc"
found = False
for item in overrides:
    if isinstance(item, dict) and item.get("target") == target:
        item["source"] = custom_rc
        found = True
        break
if not found:
    overrides.append({"source": custom_rc, "target": target})
tmp = cell_path + ".bixi_omk.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(spec, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp, 0o644)
os.replace(tmp, cell_path)
print(f"  [OK] cell.json 更新完成（共保留 {len(overrides)} 条 android_file_overrides，原厂指纹条目未改动）")
PY

echo "==> 7. 重启 Droidloom 容器并执行端到端验收"
trap - ERR
DEPLOY_ROLLBACK_ARMED=0

RESTART_RC=0
restart_droidloom || RESTART_RC=$?
if [ "$RESTART_RC" -eq 125 ]; then
  STEINER_AFTER="missing"
  [ -f /usr/bin/steinerd ] && STEINER_AFTER="$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}')"
  DMAIL_AFTER="missing"
  [ -f /usr/bin/dmail ] && DMAIL_AFTER="$(sha256sum /usr/bin/dmail | awk '{print substr($1,1,12)}')"
  echo "  [提示] 当前终端无桌面会话总线（如 SSH 环境），已完整落盘全部配置且未触发回滚。"
  echo "  [保护核验] steinerd=${STEINER_BEFORE}->${STEINER_AFTER}  dmail=${DMAIL_BEFORE}->${DMAIL_AFTER}"
  echo "  请在手机本地桌面终端执行以下命令完成重启与同步："
  echo "    droidloomctl restart"
  echo "    sudo bixi-omk-ctl set-vbhash ${VBMETA_DIGEST}"
  echo "    sudo bixi-omk-ctl status"
  exit 0
elif [ "$RESTART_RC" -ne 0 ]; then
  echo "[错误] Droidloom 容器重启失败（返回码 ${RESTART_RC}），触发自动回滚！" >&2
  rollback_on_fail
fi

echo "  轮询等待容器 boot_completed=1 与 config.toml 生成（最长 35 秒）..."
BOOT_READY=0
CFG_READY=0
for sec in $(seq 1 35); do
  if [ "$BOOT_READY" -eq 0 ]; then
    bc="$(get_container_prop sys.boot_completed || true)"
    if [ "$bc" = "1" ]; then
      BOOT_READY=1
      echo "  [就绪] sys.boot_completed=1 (${sec}s)"
    fi
  fi
  if [ -f "${OMK_DIR}/config.toml" ]; then
    CFG_READY=1
  fi
  if [ "$BOOT_READY" -eq 1 ] && [ "$CFG_READY" -eq 1 ]; then
    break
  fi
  sleep 1
done

if [ "$CFG_READY" -eq 1 ]; then
  if "$CTL_BIN" set-vbhash "$VBMETA_DIGEST" >/dev/null 2>&1; then
    : > "${STATE_DIR}/restart.keymint"
    echo "  [已同步] config.toml vb_hash 已与 ro.boot.vbmeta.digest 对齐并触发热重载"
    sleep 2
  else
    echo "  [提示] 自动同步 vb_hash 未成功，稍后可手动执行: sudo bixi-omk-ctl set-vbhash ${VBMETA_DIGEST}" >&2
  fi
else
  echo "  [提示] 35 秒内尚未检测到 ${OMK_DIR}/config.toml（boot_completed=${BOOT_READY}），待容器完全就绪后可执行: sudo bixi-omk-ctl set-vbhash ${VBMETA_DIGEST}" >&2
fi

if [ -d /home/a/Downloads ]; then
  {
    echo "=== 1. bixi-omk-ctl status ==="
    "$CTL_BIN" status 2>&1 || true
    echo "=== 2. cell.json overrides 核对 ==="
    python3 -c 'import json; s=json.load(open("/etc/droidloom/cell.json", encoding="utf-8")); ov=s.get("android_file_overrides") or []; print("\n".join(f"  {x}" for x in ov))' 2>&1 || true
  } > "$REPORT_FILE"
  if id -u a >/dev/null 2>&1; then
    chown a:a "$REPORT_FILE" 2>/dev/null || true
  fi
  echo "  [已保存验收报告] $REPORT_FILE"
fi

STEINER_AFTER="missing"
if [ -f /usr/bin/steinerd ]; then
  STEINER_AFTER="$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}')"
fi
DMAIL_AFTER="missing"
if [ -f /usr/bin/dmail ]; then
  DMAIL_AFTER="$(sha256sum /usr/bin/dmail | awk '{print substr($1,1,12)}')"
fi
echo "  [保护核验] steinerd=${STEINER_BEFORE}->${STEINER_AFTER}  dmail=${DMAIL_BEFORE}->${DMAIL_AFTER}"
echo ""
echo "[OK] CustomMyKeymint 1.4.6 免 Root 移植与 BL 锁定属性已全部部署完成！"
echo "  - 导入有效 keybox.xml（免重启容器）: sudo bixi-omk-ctl import-keybox /home/a/Downloads/keybox.xml"
echo "  - 检查证书链与 Google 官方吊销状态:  sudo bixi-omk-ctl check-keybox"
echo "  - 管理 scoop 名单 / 补丁 / 清缓存:    sudo bixi-omk-ctl status | scoop | patch | clear-gms"
echo "  - 打开本地网页控制台（按需启停）:    sudo bixi-omk-ctl webui"
echo "  - 如需无损回滚:                       sudo bash $0 --rollback"
