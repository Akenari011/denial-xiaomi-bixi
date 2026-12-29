#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) 宿主机原生 AOSP KeyMint V5 一键部署与回滚脚本 (v2)
# 架构核心优势（通过 Droidloom 官方 /run/keymint/worker.sock 通道，彻底告别容器注入）：
# 1) 零容器进程侵入、零 ptrace 注入、零内核 SELinux 依赖、绝不触碰 Android 系统镜像；
# 2) 原生基于 Google AOSP android17-release 官方 kmr-ta 引擎，支持 KeyMint V3/V4/V5 与 moduleHash；
# 3) 100% 保留 /etc/droidloom/cell.json 中的原厂 bixi 指纹条目，仅在 framework.rc 补齐 BL 绿色属性与禁 RKP 抢占；
# 4) 支持免重启容器热替换 keybox.xml，并可一键在 keybox 与原厂 qcom-keymint 硬件 TEE 模式间无损切换；
# 5) 绝不触碰 Slot B / persist / disk-keymint / steinerd / dmail / braun / gf3626；
# 6) 内置宿主机真实 CBOR 探活与 ERR 自动原子回滚，并支持 --rollback 无损还原。
set -euo pipefail

BASE_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
DAEMON_URL="${BASE_URL}/bixi-keybox-keymintd"
DAEMON_SHA256="89ba45a29332dc8e4f467e3e266d63f62825bd9c0dd7eac12826358fd92a9939"
CTL_URL="${BASE_URL}/bixi-keymint-ctl"
CTL_SHA256="a7f9bc78128ad1c62050adfcf59cdc177d4fb0b549b0b334e14917dd9d61b903"

DAEMON_BIN="/usr/local/bin/bixi-keybox-keymintd"
CTL_BIN="/usr/local/bin/bixi-keymint-ctl"
ETC_DIR="/etc/bixi-keymint"
CONFIG_TOML="${ETC_DIR}/config.toml"
STATE_DIR="/var/lib/bixi-keymint"
KEYBOX_FILE="${STATE_DIR}/keybox.xml"
BACKUP_DIR="/var/backups/bixi-keymint"
SOCKET_UNIT="/etc/systemd/system/bixi-keymint.socket"
SERVICE_UNIT="/etc/systemd/system/bixi-keymint.service"
MONITOR_SERVICE_UNIT="/etc/systemd/system/bixi-keymint-monitor.service"
MONITOR_TIMER_UNIT="/etc/systemd/system/bixi-keymint-monitor.timer"
SOCKET_PATH="/run/keymint/worker.sock"

CELL_JSON="/etc/droidloom/cell.json"
STOCK_RC="/usr/lib/droidloom/current/ime/droidloom-framework.rc"
CUSTOM_RC="/etc/droidloom/droidloom-framework.rc"
REPORT_FILE="/home/a/Downloads/bixi_keymint_v2_verify.txt"

USER_VBMETA=""
USER_KEYBOX=""
LOCAL_DAEMON=""
LOCAL_CTL=""
DO_ROLLBACK=0

usage() {
  echo "用法: sudo $0 [--keybox 本地keybox.xml] [--vbmeta-digest 64位十六进制] [--daemon-bin 本地二进制] [--ctl-bin 本地管理脚本] [--rollback]" >&2
}

is_hex64() {
  [[ "${1:-}" =~ ^[0-9a-fA-F]{64}$ ]]
}

while [ $# -gt 0 ]; do
  case "$1" in
    --keybox)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --keybox 缺少参数值。" >&2
        usage
        exit 2
      fi
      USER_KEYBOX="$2"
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
    --daemon-bin)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --daemon-bin 缺少参数值。" >&2
        usage
        exit 2
      fi
      LOCAL_DAEMON="$2"
      shift 2
      ;;
    --ctl-bin)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --ctl-bin 缺少参数值。" >&2
        usage
        exit 2
      fi
      LOCAL_CTL="$2"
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

if [ ! -f "$CELL_JSON" ]; then
  echo "[错误] 未找到 $CELL_JSON，请确认 Droidloom 已安装。" >&2
  exit 1
fi

restore_qcom_keymint() {
  local q_en="unknown" q_act="unknown"
  if [ -f "${BACKUP_DIR}/qcom_state.env" ]; then
    # 仅解析两行安全键值对，绝不 source 外部脚本
    q_en="$(sed -n '/^QCOM_SOCK_ENABLED=[a-z-]*$/{s/^QCOM_SOCK_ENABLED=//p;q;}' "${BACKUP_DIR}/qcom_state.env" || true)"
    q_act="$(sed -n '/^QCOM_SOCK_ACTIVE=[a-z-]*$/{s/^QCOM_SOCK_ACTIVE=//p;q;}' "${BACKUP_DIR}/qcom_state.env" || true)"
  fi
  if [ "$q_en" = "enabled" ] || [ "$q_act" = "active" ]; then
    systemctl enable --now qcom-keymint.socket >/dev/null 2>&1 || true
    echo "  [已恢复] qcom-keymint.socket（原厂高通硬件 TEE 直通）"
  fi
}

if [ "$DO_ROLLBACK" -eq 1 ]; then
  echo "==> 执行 Bixi KeyMint V5 无损回滚（保留原厂 bixi 指纹与应用数据）"
  systemctl stop bixi-keymint-monitor.timer bixi-keymint-monitor.service bixi-keymint.service bixi-keymint.socket >/dev/null 2>&1 || true
  systemctl disable bixi-keymint-monitor.timer bixi-keymint.socket >/dev/null 2>&1 || true
  rm -f "$SOCKET_UNIT" "$SERVICE_UNIT" "$MONITOR_SERVICE_UNIT" "$MONITOR_TIMER_UNIT"
  systemctl daemon-reload

  VENDOR_DLKM_FLAG="${BACKUP_DIR}/vendor_dlkm_managed.flag"
  VENDOR_DLKM_MANAGED=0
  [ -f "$VENDOR_DLKM_FLAG" ] && VENDOR_DLKM_MANAGED=1
  if [ -d "${BACKUP_DIR}/stock-fp-orig" ] && [ -d /etc/droidloom/stock-fp ]; then
    for pf in "${BACKUP_DIR}/stock-fp-orig"/*.prop; do
      [ -f "$pf" ] || continue
      base_pf="$(basename "$pf")"
      if [ "$VENDOR_DLKM_MANAGED" -eq 1 ] && [ "$base_pf" = "vendor_dlkm.build.prop" ]; then
        continue
      fi
      install -m 0644 -o root -g root "$pf" "/etc/droidloom/stock-fp/${base_pf}"
    done
    echo "  [已还原] /etc/droidloom/stock-fp 原厂 bixi 指纹 prop"
  fi
  if [ "$VENDOR_DLKM_MANAGED" -eq 1 ]; then
    rm -f /etc/droidloom/stock-fp/vendor_dlkm.build.prop "${BACKUP_DIR}/stock-fp-orig/vendor_dlkm.build.prop" "$VENDOR_DLKM_FLAG"
    echo "  [已清理] 动态纳管的 vendor_dlkm.build.prop 覆盖文件与标记"
  fi
  rm -f "${STATE_DIR}/active_pif.json"
  if [ -f "$CONFIG_TOML" ]; then
    python3 - "$CONFIG_TOML" <<'PY' >/dev/null 2>&1 || true
import os, re, sys, tomllib
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
ids = {"brand": "Xiaomi", "device": "bixi", "product": "bixi", "manufacturer": "Xiaomi", "model": "2505APX7BC"}
lines = txt.splitlines(keepends=True)
if lines and not lines[-1].endswith("\n"):
    lines[-1] += "\n"
header_re = re.compile(r"^[ \t]*(\[\[?)([A-Za-z0-9_.-]+)(\]\]?)[ \t]*(?:#.*)?$")
key_re = re.compile(r"^([ \t]*)([A-Za-z0-9_-]+)([ \t]*=[ \t]*)(.*)$")
out, in_sec, seen_sec, rem = [], False, False, dict(ids)
for line in lines:
    st = line.rstrip("\r\n")
    hm = header_re.match(st)
    if hm:
        if in_sec and rem:
            for k, v in rem.items():
                out.append(f'{k} = "{v}"\n')
            rem.clear()
        in_sec = (hm.group(1) == "[" and hm.group(3) == "]" and hm.group(2) == "attestation_ids")
        if in_sec:
            seen_sec = True
        out.append(line)
        continue
    if in_sec:
        km = key_re.match(st)
        if km and km.group(2) in rem:
            v = rem.pop(km.group(2))
            out.append(f'{km.group(1)}{km.group(2)}{km.group(3)}"{v}"\n')
            continue
    out.append(line)
if in_sec and rem:
    for k, v in rem.items():
        out.append(f'{k} = "{v}"\n')
elif not seen_sec and rem:
    if out and out[-1].strip():
        out.append("\n")
    out.append("[attestation_ids]\n")
    for k, v in rem.items():
        out.append(f'{k} = "{v}"\n')
new_txt = "".join(out)
tomllib.loads(new_txt)
tmp = p + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(new_txt)
os.chmod(tmp, 0o600)
os.replace(tmp, p)
PY
  fi

  if [ -f "${BACKUP_DIR}/cell.json.before_kmv2" ]; then
    cp -a "${BACKUP_DIR}/cell.json.before_kmv2" "$CELL_JSON"
    echo "  [已恢复] $CELL_JSON"
  else
    python3 - "$CELL_JSON" "$STOCK_RC" "$VENDOR_DLKM_MANAGED" <<'PY'
import json, os, sys
p, stock_rc, dlkm_managed = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
spec = json.load(open(p, encoding="utf-8"))
overrides = spec.get("android_file_overrides")
if isinstance(overrides, list):
    new_overrides = []
    for item in overrides:
        if (
            dlkm_managed
            and isinstance(item, dict)
            and item.get("target") == "/vendor/vendor_dlkm/etc/build.prop"
            and item.get("source") == "/etc/droidloom/stock-fp/vendor_dlkm.build.prop"
        ):
            continue
        if isinstance(item, dict) and item.get("target") == "/vendor/etc/init/droidloom-framework.rc":
            item["source"] = stock_rc
        new_overrides.append(item)
    spec["android_file_overrides"] = new_overrides
tmp = p + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(spec, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp, 0o644)
os.replace(tmp, p)
PY
    echo "  [已还原] $CELL_JSON 中 droidloom-framework.rc 指向官方文件并清理托管条目"
  fi

  if [ -f "${BACKUP_DIR}/droidloom-framework.rc.before_kmv2" ]; then
    cp -a "${BACKUP_DIR}/droidloom-framework.rc.before_kmv2" "$CUSTOM_RC"
  else
    rm -f "$CUSTOM_RC"
  fi

  if [ -f "${BACKUP_DIR}/bixi-keymint-ctl.before_kmv2" ]; then
    cp -a "${BACKUP_DIR}/bixi-keymint-ctl.before_kmv2" "$CTL_BIN"
    chmod 0755 "$CTL_BIN"
  else
    rm -f "$CTL_BIN"
  fi
  rm -f "$DAEMON_BIN"
  restore_qcom_keymint
  echo "  [保留] ${STATE_DIR} 中用户 keybox.xml / master.key 未删除，以防丢失密钥"
  echo "[OK] 已完成宿主机与容器配置无损回滚！请在桌面终端执行: droidloomctl restart"
  exit 0
fi

echo "==> 0. 前置环境与参数安全校验"
if ! is_hex64 "$DAEMON_SHA256" || ! is_hex64 "$CTL_SHA256"; then
  echo "[错误] 脚本内置 SHA-256 校验值异常，中止执行。" >&2
  exit 1
fi
if [ -n "$LOCAL_DAEMON" ] && { [ ! -f "$LOCAL_DAEMON" ] || [ ! -r "$LOCAL_DAEMON" ]; }; then
  echo "[错误] 指定的本地二进制不存在或不可读: $LOCAL_DAEMON" >&2
  exit 1
fi
if [ -n "$LOCAL_CTL" ] && { [ ! -f "$LOCAL_CTL" ] || [ ! -r "$LOCAL_CTL" ]; }; then
  echo "[错误] 指定的本地管理脚本不存在或不可读: $LOCAL_CTL" >&2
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
  echo "[错误] 未找到原版框架配置: $STOCK_RC" >&2
  exit 1
fi
if ! command -v python3 >/dev/null 2>&1 || ! command -v systemctl >/dev/null 2>&1; then
  echo "[错误] 缺少 python3 / systemctl，请检查宿主机环境。" >&2
  exit 1
fi
if { [ -z "$LOCAL_DAEMON" ] || [ -z "$LOCAL_CTL" ]; } && ! command -v curl >/dev/null 2>&1; then
  echo "[错误] 在线下载模式需要 curl（或通过 --daemon-bin 与 --ctl-bin 进行全离线部署）。" >&2
  exit 1
fi
ARCH="$(uname -m)"
if [ "$ARCH" != "aarch64" ]; then
  echo "[错误] 本预编译守护进程仅支持 aarch64，当前架构: $ARCH" >&2
  exit 1
fi

STEINER_BEFORE="missing"
[ -f /usr/bin/steinerd ] && STEINER_BEFORE="$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}')"
DMAIL_BEFORE="missing"
[ -f /usr/bin/dmail ] && DMAIL_BEFORE="$(sha256sum /usr/bin/dmail | awk '{print substr($1,1,12)}')"

TMP_WORK="$(mktemp -d /tmp/bixi-keymint-v2.XXXXXX)"
DEPLOY_ROLLBACK_ARMED=0
cleanup_tmp() {
  rm -rf "$TMP_WORK"
}
trap cleanup_tmp EXIT

echo "==> 1. 下载并逐字节校验 bixi-keybox-keymintd 与 bixi-keymint-ctl"
DAEMON_TMP="${TMP_WORK}/bixi-keybox-keymintd"
if [ -n "$LOCAL_DAEMON" ]; then
  cp -a "$LOCAL_DAEMON" "$DAEMON_TMP"
else
  curl -fSL --retry 3 --connect-timeout 15 -o "$DAEMON_TMP" "$DAEMON_URL"
fi
GOT_DAEMON_SHA="$(sha256sum "$DAEMON_TMP" | awk '{print $1}')"
if [ "$GOT_DAEMON_SHA" != "$DAEMON_SHA256" ]; then
  echo "[错误] bixi-keybox-keymintd SHA-256 校验失败 (期望 $DAEMON_SHA256, 实际 $GOT_DAEMON_SHA)" >&2
  exit 1
fi
chmod 0755 "$DAEMON_TMP"
"$DAEMON_TMP" --help >/dev/null 2>&1
echo "  [校验通过] bixi-keybox-keymintd (${GOT_DAEMON_SHA:0:12}...)"

CTL_TMP="${TMP_WORK}/bixi-keymint-ctl"
if [ -n "$LOCAL_CTL" ]; then
  cp -a "$LOCAL_CTL" "$CTL_TMP"
else
  curl -fSL --retry 3 --connect-timeout 15 -o "$CTL_TMP" "$CTL_URL"
fi
GOT_CTL_SHA="$(sha256sum "$CTL_TMP" | awk '{print $1}')"
if [ "$GOT_CTL_SHA" != "$CTL_SHA256" ]; then
  echo "[错误] bixi-keymint-ctl SHA-256 校验失败 (期望 $CTL_SHA256, 实际 $GOT_CTL_SHA)" >&2
  exit 1
fi
echo "  [校验通过] bixi-keymint-ctl (${GOT_CTL_SHA:0:12}...)"

if [ -n "$USER_KEYBOX" ]; then
  "$DAEMON_TMP" --validate-keybox "$USER_KEYBOX"
fi

echo "==> 2. 备份现有宿主机 KeyMint 与 Droidloom 配置"
mkdir -p "$BACKUP_DIR" "$ETC_DIR" "$STATE_DIR"
chmod 0700 "$STATE_DIR"
TS="$(date +%Y%m%d_%H%M%S)"
cp -a "$CELL_JSON" "${BACKUP_DIR}/cell.json.${TS}"
[ -f "${BACKUP_DIR}/cell.json.before_kmv2" ] || cp -a "$CELL_JSON" "${BACKUP_DIR}/cell.json.before_kmv2"

HAD_PREV_RC=0
if [ -f "$CUSTOM_RC" ]; then
  cp -a "$CUSTOM_RC" "${BACKUP_DIR}/droidloom-framework.rc.${TS}"
  [ -f "${BACKUP_DIR}/droidloom-framework.rc.before_kmv2" ] || cp -a "$CUSTOM_RC" "${BACKUP_DIR}/droidloom-framework.rc.before_kmv2"
  HAD_PREV_RC=1
fi
HAD_PREV_CTL=0
if [ -f "$CTL_BIN" ]; then
  cp -a "$CTL_BIN" "${BACKUP_DIR}/bixi-keymint-ctl.${TS}"
  [ -f "${BACKUP_DIR}/bixi-keymint-ctl.before_kmv2" ] || cp -a "$CTL_BIN" "${BACKUP_DIR}/bixi-keymint-ctl.before_kmv2"
  HAD_PREV_CTL=1
fi
HAD_PREV_DAEMON=0
if [ -f "$DAEMON_BIN" ]; then
  cp -a "$DAEMON_BIN" "${BACKUP_DIR}/bixi-keybox-keymintd.${TS}"
  HAD_PREV_DAEMON=1
fi
HAD_PREV_SOCKET_UNIT=0
if [ -f "$SOCKET_UNIT" ]; then
  cp -a "$SOCKET_UNIT" "${BACKUP_DIR}/bixi-keymint.socket.${TS}"
  HAD_PREV_SOCKET_UNIT=1
fi
HAD_PREV_SERVICE_UNIT=0
if [ -f "$SERVICE_UNIT" ]; then
  cp -a "$SERVICE_UNIT" "${BACKUP_DIR}/bixi-keymint.service.${TS}"
  HAD_PREV_SERVICE_UNIT=1
fi
HAD_PREV_MON_SVC=0
if [ -f "$MONITOR_SERVICE_UNIT" ]; then
  cp -a "$MONITOR_SERVICE_UNIT" "${BACKUP_DIR}/bixi-keymint-monitor.service.${TS}"
  HAD_PREV_MON_SVC=1
fi
HAD_PREV_MON_TMR=0
if [ -f "$MONITOR_TIMER_UNIT" ]; then
  cp -a "$MONITOR_TIMER_UNIT" "${BACKUP_DIR}/bixi-keymint-monitor.timer.${TS}"
  HAD_PREV_MON_TMR=1
fi
PREV_BIXI_ACTIVE="$(systemctl is-active bixi-keymint.socket 2>/dev/null || echo inactive)"
PREV_MON_ENABLED="$(systemctl is-enabled bixi-keymint-monitor.timer 2>/dev/null || echo disabled)"
PREV_MON_ACTIVE="$(systemctl is-active bixi-keymint-monitor.timer 2>/dev/null || echo inactive)"
if [ ! -f "${BACKUP_DIR}/qcom_state.env" ]; then
  Q_EN="$(systemctl is-enabled qcom-keymint.socket 2>/dev/null || echo disabled)"
  Q_ACT="$(systemctl is-active qcom-keymint.socket 2>/dev/null || echo inactive)"
  printf 'QCOM_SOCK_ENABLED=%s\nQCOM_SOCK_ACTIVE=%s\n' "$Q_EN" "$Q_ACT" > "${BACKUP_DIR}/qcom_state.env"
fi

rollback_on_fail() {
  trap - ERR
  DEPLOY_ROLLBACK_ARMED=0
  set +e
  echo "!! 部署或宿主机探活失败，正在自动原子回滚配置 !!" >&2
  systemctl stop bixi-keymint-monitor.timer bixi-keymint-monitor.service bixi-keymint.service bixi-keymint.socket >/dev/null 2>&1 || true
  systemctl disable bixi-keymint-monitor.timer bixi-keymint.socket >/dev/null 2>&1 || true
  if [ "$HAD_PREV_SOCKET_UNIT" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-keymint.socket.${TS}" "$SOCKET_UNIT" 2>/dev/null || true
  else
    rm -f "$SOCKET_UNIT"
  fi
  if [ "$HAD_PREV_SERVICE_UNIT" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-keymint.service.${TS}" "$SERVICE_UNIT" 2>/dev/null || true
  else
    rm -f "$SERVICE_UNIT"
  fi
  if [ "$HAD_PREV_MON_SVC" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-keymint-monitor.service.${TS}" "$MONITOR_SERVICE_UNIT" 2>/dev/null || true
  else
    rm -f "$MONITOR_SERVICE_UNIT"
  fi
  if [ "$HAD_PREV_MON_TMR" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-keymint-monitor.timer.${TS}" "$MONITOR_TIMER_UNIT" 2>/dev/null || true
  else
    rm -f "$MONITOR_TIMER_UNIT"
  fi
  systemctl daemon-reload >/dev/null 2>&1 || true
  cp -a "${BACKUP_DIR}/cell.json.${TS}" "$CELL_JSON" 2>/dev/null || true
  if [ "$HAD_PREV_RC" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/droidloom-framework.rc.${TS}" "$CUSTOM_RC" 2>/dev/null || true
  else
    rm -f "$CUSTOM_RC" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_CTL" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-keymint-ctl.${TS}" "$CTL_BIN" 2>/dev/null || true
    chmod 0755 "$CTL_BIN" 2>/dev/null || true
  else
    rm -f "$CTL_BIN" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_DAEMON" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-keybox-keymintd.${TS}" "$DAEMON_BIN" 2>/dev/null || true
    chmod 0755 "$DAEMON_BIN" 2>/dev/null || true
  else
    rm -f "$DAEMON_BIN" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_MON_TMR" -eq 1 ] && { [ "$PREV_MON_ENABLED" = "enabled" ] || [ "$PREV_MON_ACTIVE" = "active" ]; }; then
    systemctl enable --now bixi-keymint-monitor.timer >/dev/null 2>&1 || true
  fi
  if [ "$HAD_PREV_SOCKET_UNIT" -eq 1 ] && [ "$PREV_BIXI_ACTIVE" = "active" ]; then
    systemctl enable --now bixi-keymint.socket >/dev/null 2>&1 || true
    echo "  [已恢复] 先前版本的 bixi-keymint.socket" >&2
  else
    restore_qcom_keymint
  fi
  exit 1
}

on_err() {
  if [ "${DEPLOY_ROLLBACK_ARMED:-0}" -eq 1 ]; then
    rollback_on_fail
  fi
}
DEPLOY_ROLLBACK_ARMED=1
trap on_err ERR

echo "==> 3. 确定 64 位 vbmeta digest 并生成宿主机 /etc/bixi-keymint/config.toml"
VBMETA_DIGEST=""
if [ -n "$USER_VBMETA" ]; then
  VBMETA_DIGEST="$(printf '%s' "$USER_VBMETA" | tr 'A-F' 'a-f')"
elif [ -f "$CONFIG_TOML" ]; then
  VBMETA_DIGEST="$(sed -n '/^[[:space:]]*vb_hash[[:space:]]*=[[:space:]]*"[0-9a-fA-F]\{64\}"/{s/^[[:space:]]*vb_hash[[:space:]]*=[[:space:]]*"\([0-9a-fA-F]\{64\}\)".*$/\1/p;q;}' "$CONFIG_TOML" | tr 'A-F' 'a-f' || true)"
fi
if [ -z "$VBMETA_DIGEST" ] && [ -f "$CUSTOM_RC" ]; then
  VBMETA_DIGEST="$(sed -n '/^[[:space:]]*setprop ro\.boot\.vbmeta\.digest[[:space:]]\+[0-9a-fA-F]\{64\}/{s/^[[:space:]]*setprop ro\.boot\.vbmeta\.digest[[:space:]]\+\([0-9a-fA-F]\{64\}\).*$/\1/p;q;}' "$CUSTOM_RC" | tr 'A-F' 'a-f' || true)"
fi
if [ -z "$VBMETA_DIGEST" ]; then
  VBMETA_DIGEST="$(printf 'bixi-vbmeta:%s' "$(cat /etc/machine-id 2>/dev/null || echo bixi)" | sha256sum | awk '{print $1}')"
fi
if ! is_hex64 "$VBMETA_DIGEST"; then
  echo "[错误] vbmeta digest 无效: $VBMETA_DIGEST" >&2
  rollback_on_fail
fi
echo "  使用 vbmeta digest: ${VBMETA_DIGEST:0:16}...${VBMETA_DIGEST:48:16}"

if [ ! -f "$CONFIG_TOML" ]; then
  cat > "${TMP_WORK}/config.toml" <<EOF
# Xiaomi MIX Flip 2 (bixi) 宿主机原生 AOSP KeyMint V5 配置
[trust]
vb_hash = "${VBMETA_DIGEST}"
security_patch = "auto"

[attestation_ids]
brand = "Xiaomi"
device = "bixi"
product = "bixi"
manufacturer = "Xiaomi"
model = "2505APX7BC"
EOF
  install -m 0600 -o root -g root "${TMP_WORK}/config.toml" "${CONFIG_TOML}.new"
  mv -f "${CONFIG_TOML}.new" "$CONFIG_TOML"
elif [ -n "$USER_VBMETA" ]; then
  python3 - "$CONFIG_TOML" "$VBMETA_DIGEST" <<'PY'
import os, re, sys, tomllib
p, digest = sys.argv[1], sys.argv[2]
txt = open(p, encoding="utf-8").read()
lines = txt.splitlines(keepends=True)
if lines and not lines[-1].endswith("\n"):
    lines[-1] += "\n"
header_re = re.compile(r"^[ \t]*(\[\[?)([A-Za-z0-9_.-]+)(\]\]?)[ \t]*(?:#.*)?$")
key_re = re.compile(r"^([ \t]*)(vb_hash)([ \t]*=[ \t]*)(.*)$")

def split_comment(s: str) -> str:
    in_str = None
    i, n = 0, len(s)
    while i < n:
        ch = s[i]
        if in_str == '"':
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                in_str = None
        elif in_str == "'":
            if ch == "'":
                in_str = None
        else:
            if ch in ('"', "'"):
                in_str = ch
            elif ch == "#":
                j = i
                while j > 0 and s[j - 1] in (" ", "\t"):
                    j -= 1
                return s[j:]
        i += 1
    return ""

out = []
in_trust = False
seen_trust = False
written = False
for line in lines:
    stripped = line.rstrip("\r\n")
    hm = header_re.match(stripped)
    if hm:
        if in_trust and not written:
            out.append(f'vb_hash = "{digest}"\n')
            written = True
        in_trust = (hm.group(1) == "[" and hm.group(3) == "]" and hm.group(2) == "trust")
        if in_trust:
            seen_trust = True
        out.append(line)
        continue
    if in_trust and not written:
        km = key_re.match(stripped)
        if km:
            c = split_comment(km.group(4))
            out.append(f'{km.group(1)}vb_hash{km.group(3)}"{digest}"{c}\n')
            written = True
            continue
    out.append(line)

if in_trust and not written:
    out.append(f'vb_hash = "{digest}"\n')
    written = True
elif not seen_trust and not written:
    if out and out[-1].strip():
        out.append("\n")
    out.append(f'[trust]\nvb_hash = "{digest}"\n')

new_txt = "".join(out)
tomllib.loads(new_txt)
tmp = p + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(new_txt)
os.chmod(tmp, 0o600)
os.replace(tmp, p)
PY
fi

echo "==> 4. 安装宿主机二进制、管理工具与 systemd socket/service"
install -m 0755 -o root -g root "$DAEMON_TMP" "${DAEMON_BIN}.new"
mv -f "${DAEMON_BIN}.new" "$DAEMON_BIN"
install -m 0755 -o root -g root "$CTL_TMP" "${CTL_BIN}.new"
mv -f "${CTL_BIN}.new" "$CTL_BIN"

if [ -n "$USER_KEYBOX" ]; then
  install -m 0600 -o root -g root "$USER_KEYBOX" "${KEYBOX_FILE}.new"
  mv -f "${KEYBOX_FILE}.new" "$KEYBOX_FILE"
  echo "  [已导入] 用户 keybox.xml -> $KEYBOX_FILE"
fi

cat > "${TMP_WORK}/bixi-keymint.socket" <<'EOF'
[Unit]
Description=Xiaomi MIX Flip 2 (bixi) Host AOSP KeyMint V5 Socket
Before=droidloomd.service phonewave-droidloom.service
Conflicts=qcom-keymint.socket qcom-keymint.service

[Socket]
ListenStream=/run/keymint/worker.sock
DirectoryMode=0755
SocketUser=root
SocketGroup=root
SocketMode=0600
Accept=no
RemoveOnStop=yes

[Install]
WantedBy=sockets.target
EOF

cat > "${TMP_WORK}/bixi-keymint.service" <<'EOF'
[Unit]
Description=Xiaomi MIX Flip 2 (bixi) Host AOSP KeyMint V5 Daemon
Requires=bixi-keymint.socket
After=bixi-keymint.socket

[Service]
Type=simple
User=root
Group=root
ExecStart=/usr/local/bin/bixi-keybox-keymintd
ExecReload=/usr/bin/kill -HUP $MAINPID
StandardError=journal
LimitCORE=0
NoNewPrivileges=yes
ProtectHome=yes
ProtectSystem=strict
StateDirectory=bixi-keymint
StateDirectoryMode=0700
ReadWritePaths=/var/lib/bixi-keymint /run/keymint
Restart=on-failure
RestartSec=2s
EOF

install -m 0644 -o root -g root "${TMP_WORK}/bixi-keymint.socket" "$SOCKET_UNIT"
install -m 0644 -o root -g root "${TMP_WORK}/bixi-keymint.service" "$SERVICE_UNIT"

cat > "${TMP_WORK}/bixi-keymint-monitor.service" <<'EOF'
[Unit]
Description=Xiaomi MIX Flip 2 (bixi) KeyMint Keybox Expiry and Revocation Check
After=network-online.target bixi-keymint.socket
Wants=network-online.target

[Service]
Type=oneshot
User=root
Group=root
ExecStart=/usr/local/bin/bixi-keymint-ctl monitor run
LimitCORE=0
NoNewPrivileges=yes
ProtectHome=yes
PrivateTmp=yes
EOF

cat > "${TMP_WORK}/bixi-keymint-monitor.timer" <<'EOF'
[Unit]
Description=Xiaomi MIX Flip 2 (bixi) Periodic KeyMint Keybox Check Timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=6h
Persistent=true

[Install]
WantedBy=timers.target
EOF

install -m 0644 -o root -g root "${TMP_WORK}/bixi-keymint-monitor.service" "$MONITOR_SERVICE_UNIT"
install -m 0644 -o root -g root "${TMP_WORK}/bixi-keymint-monitor.timer" "$MONITOR_TIMER_UNIT"

# 优雅停用 qcom-keymint 释放 /run/keymint/worker.sock（绝不触碰 disk-keymint）
systemctl stop qcom-keymint.service qcom-keymint.socket >/dev/null 2>&1 || true
systemctl disable qcom-keymint.socket >/dev/null 2>&1 || true
systemctl stop bixi-keymint.service bixi-keymint.socket >/dev/null 2>&1 || true
systemctl daemon-reload
systemctl enable --now bixi-keymint.socket

echo "==> 5. 对 /run/keymint/worker.sock 执行真实 CBOR 硬件信息探活"
"$DAEMON_BIN" --probe "$SOCKET_PATH"

echo "==> 6. 极简更新 /etc/droidloom/droidloom-framework.rc 与 cell.json（零容器服务、零注入、保留原厂 bixi 指纹）"
RC_BASE="${TMP_WORK}/framework.rc.base"
if [ -f "$CUSTOM_RC" ]; then
  python3 - "$CUSTOM_RC" "$RC_BASE" <<'PY'
import re, sys
src, dst = sys.argv[1], sys.argv[2]
txt = open(src, encoding="utf-8").read()
# 同时清理旧版 v1 OMK 块与本版旧块，保证绝对幂等干净
txt = re.sub(r"\n?# >>> BIXI-OMK-BEGIN >>>.*?# <<< BIXI-OMK-END <<<\n?", "\n", txt, flags=re.S)
txt = re.sub(r"\n?# >>> BIXI-KEYMINT-BEGIN >>>.*?# <<< BIXI-KEYMINT-END <<<\n?", "\n", txt, flags=re.S)
open(dst, "w", encoding="utf-8").write(txt.rstrip() + "\n")
PY
else
  cp -a "$STOCK_RC" "$RC_BASE"
fi

cat >> "$RC_BASE" <<EOF

# >>> BIXI-KEYMINT-BEGIN >>>
# Xiaomi MIX Flip 2 (bixi) 宿主机 KeyMint V5 配套属性（绝不在 early-init 改动 LocalTa 依赖的 ro.boot.vbmeta.*）
on early-init
    setprop ro.boot.flash.locked 1
    setprop ro.boot.warranty_bit 0
    setprop ro.warranty_bit 0
    setprop ro.vendor.boot.warranty_bit 0
    setprop ro.vendor.warranty_bit 0
    setprop ro.secureboot.lockstate locked
    setprop remote_provisioning.tee.rkp_only false
    setprop remote_provisioning.hostname ""

on post-fs-data
    setprop sys.oem_unlock_allowed 0
    setprop remote_provisioning.tee.rkp_only false
    setprop remote_provisioning.hostname ""

# 等容器 LocalTa 完成 BootInfo 初始化并解锁 User 0 后，再补齐原本为空的 vbmeta/crypto 只读展示属性
on property:sys.boot_completed=1
    setprop ro.boot.vbmeta.device_state locked
    setprop ro.boot.vbmeta.hash_alg sha256
    setprop ro.boot.vbmeta.avb_version 1.2
    setprop ro.boot.vbmeta.size 19968
    setprop ro.boot.vbmeta.invalidate_on_error yes
    setprop ro.boot.vbmeta.digest ${VBMETA_DIGEST}
    setprop vendor.boot.vbmeta.device_state locked
    setprop vendor.boot.verifiedbootstate green
    setprop ro.crypto.state encrypted
# <<< BIXI-KEYMINT-END <<<
EOF

install -m 0644 -o root -g root "$RC_BASE" "${CUSTOM_RC}.new"
mv -f "${CUSTOM_RC}.new" "$CUSTOM_RC"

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
tmp = cell_path + ".bixi_kmv2.tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(spec, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp, 0o644)
os.replace(tmp, cell_path)
print(f"  [OK] cell.json 更新完成（共保留 {len(overrides)} 条 android_file_overrides，原厂 bixi 指纹未改动）")
PY

trap - ERR
DEPLOY_ROLLBACK_ARMED=0

if [ -d /home/a/Downloads ]; then
  {
    echo "=== 1. bixi-keymint-ctl status ==="
    "$CTL_BIN" status 2>&1 || true
    echo "=== 2. cell.json overrides ==="
    python3 -c 'import json; s=json.load(open("/etc/droidloom/cell.json", encoding="utf-8")); ov=s.get("android_file_overrides") or []; print("\n".join(f"  {x}" for x in ov))' 2>&1 || true
  } > "$REPORT_FILE"
  if id -u a >/dev/null 2>&1; then
    chown a:a "$REPORT_FILE" 2>/dev/null || true
  fi
  echo "  [已保存验收报告] $REPORT_FILE"
fi

STEINER_AFTER="missing"
[ -f /usr/bin/steinerd ] && STEINER_AFTER="$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}')"
DMAIL_AFTER="missing"
[ -f /usr/bin/dmail ] && DMAIL_AFTER="$(sha256sum /usr/bin/dmail | awk '{print substr($1,1,12)}')"
echo "  [保护核验] steinerd=${STEINER_BEFORE}->${STEINER_AFTER}  dmail=${DMAIL_BEFORE}->${DMAIL_AFTER}"
echo ""
echo "[OK] 宿主机原生 AOSP KeyMint V5 (v2.2) 已部署并探活通过！"
echo "  1. 请在当前桌面终端执行一次普通用户重启让容器连上新后端: droidloomctl restart"
echo "  2. 导入你自备的有效 keybox.xml 并一键三绿对齐（免重启）: sudo bixi-keymint-ctl import-keybox /home/a/Downloads/keybox.xml && sudo bixi-keymint-ctl preset"
echo "  3. 打开本机液态玻璃控制台 (127.0.0.1:18765):             sudo bixi-keymint-ctl webui"
echo "  4. 如需一键切回高通硬件 TEE 直通或完全回滚:              sudo bixi-keymint-ctl mode qcom  或  sudo bash $0 --rollback"
