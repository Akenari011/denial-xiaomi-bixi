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
DAEMON_SHA256="fcd290957965845c26473c4d16aa51c45ecaf28f411744826308345372e5ed53"
CTL_URL="${BASE_URL}/bixi-keymint-ctl"
CTL_SHA256="e07f01db061f97712b18e1ae7e9f5ff775ae0994e9fd2b7fa3b80d44b4decfa7"
INIT_WRAP_URL="${BASE_URL}/bixi-init-wrap"
INIT_WRAP_SHA256="f66ff15ac55cec6ea12f705710954649b598d31a5cb79934b0bec048fbf1da82"
SELINUX_SO_URL="${BASE_URL}/libbixi_selinux_compat.so"
SELINUX_SO_SHA256="e3aa2f472a5fb4d2830ecdb2e698f6f41e137c7d478b042e6ef2fc911f35ccc3"

DAEMON_BIN="/usr/local/bin/bixi-keybox-keymintd"
CTL_BIN="/usr/local/bin/bixi-keymint-ctl"
LIB_DIR="/usr/local/lib/bixi-keymint"
SELINUX_SO_BIN="${LIB_DIR}/libbixi_selinux_compat.so"
SELINUX_SO_STOCK="/usr/lib/droidloom/current/lib64/libdroidloom_selinux_compat.so"
INIT_WRAP_BIN="/etc/droidloom/stock-fp/bixi-init-wrap"
STOCK_CMDLINE="/etc/droidloom/stock-fp/cmdline"
STOCK_OTACERTS="/etc/droidloom/stock-fp/otacerts.zip"
STOCK_APP_WIDGETS_XML="/etc/droidloom/stock-fp/app_widgets.xml"
PIF_RUNTIME_CONF="/etc/droidloom/stock-fp/pif_runtime.conf"
ROM_SIG_DER="/etc/droidloom/stock-fp/rom_sig.der"
STEALTH_OFF_FLAG="/etc/droidloom/stock-fp/selinux-stealth.off"
VENDOR_DLKM_PROP="/etc/droidloom/stock-fp/vendor_dlkm.build.prop"
VENDOR_PROP="/etc/droidloom/stock-fp/vendor.build.prop"
ETC_DIR="/etc/bixi-keymint"
CONFIG_TOML="${ETC_DIR}/config.toml"
STATE_DIR="/var/lib/bixi-keymint"
KEYBOX_FILE="${STATE_DIR}/keybox.xml"
SERIALNO_FILE="${STATE_DIR}/serialno"
BACKUP_DIR="/var/backups/bixi-keymint"
VENDOR_DLKM_ORIG="${BACKUP_DIR}/stock-fp-orig/vendor_dlkm.build.prop"
VENDOR_PROP_ORIG="${BACKUP_DIR}/stock-fp-orig/vendor.build.prop"
APP_WIDGETS_ORIG_XML="${BACKUP_DIR}/stock-fp-orig/app_widgets.xml"
VENDOR_DLKM_FLAG="${BACKUP_DIR}/vendor_dlkm_managed.flag"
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
LOCAL_INIT_WRAP=""
LOCAL_SELINUX_SO=""
ENABLE_STEALTH=1
DO_ROLLBACK=0

usage() {
  echo "用法: sudo $0 [--keybox 本地keybox.xml] [--vbmeta-digest 64位十六进制] [--daemon-bin 本地二进制] [--ctl-bin 本地管理脚本] [--init-wrap-bin 本地init包装器] [--selinux-so 本地SELinux伪装库] [--no-stealth] [--rollback]" >&2
  echo "  说明: --no-stealth 仅跳过本次部署时自动开启 v2.7 双层隐身增强，不修改既有 stealth 状态。" >&2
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
    --init-wrap-bin)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --init-wrap-bin 缺少参数值。" >&2
        usage
        exit 2
      fi
      LOCAL_INIT_WRAP="$2"
      shift 2
      ;;
    --selinux-so)
      if [ $# -lt 2 ] || [ -z "${2:-}" ]; then
        echo "[错误] --selinux-so 缺少参数值。" >&2
        usage
        exit 2
      fi
      LOCAL_SELINUX_SO="$2"
      shift 2
      ;;
    --no-stealth)
      ENABLE_STEALTH=0
      shift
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
  if [ -f "${BACKUP_DIR}/bixi-init-wrap.orig" ] && [ -d /etc/droidloom/stock-fp ]; then
    install -m 0755 -o root -g root "${BACKUP_DIR}/bixi-init-wrap.orig" "$INIT_WRAP_BIN"
    echo "  [已还原] 原版 /etc/droidloom/stock-fp/bixi-init-wrap"
  fi
  rm -f "$STOCK_CMDLINE" "$STOCK_OTACERTS" "$STOCK_APP_WIDGETS_XML" "$APP_WIDGETS_ORIG_XML" "$PIF_RUNTIME_CONF" "$ROM_SIG_DER" "$STEALTH_OFF_FLAG" "$SELINUX_SO_BIN"
  rmdir "$LIB_DIR" >/dev/null 2>&1 || true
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
        if km and km.group(2) == "serial":
            continue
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
    python3 - "$CELL_JSON" "$STOCK_RC" "$SELINUX_SO_STOCK" "$VENDOR_DLKM_MANAGED" <<'PY'
import json, os, sys
p, stock_rc, stock_selinux, dlkm_managed = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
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
        if isinstance(item, dict) and item.get("target") == "/vendor/lib64/libdroidloom_selinux_compat.so":
            item["source"] = stock_selinux
        new_overrides.append(item)
    spec["android_file_overrides"] = new_overrides
tmp = p + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(spec, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp, 0o644)
os.replace(tmp, p)
PY
    echo "  [已还原] $CELL_JSON 中 droidloom-framework.rc / libdroidloom_selinux_compat.so 并清理托管条目"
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
if ! is_hex64 "$DAEMON_SHA256" || ! is_hex64 "$CTL_SHA256" || ! is_hex64 "$INIT_WRAP_SHA256" || ! is_hex64 "$SELINUX_SO_SHA256"; then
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
if [ -n "$LOCAL_INIT_WRAP" ] && { [ ! -f "$LOCAL_INIT_WRAP" ] || [ ! -r "$LOCAL_INIT_WRAP" ]; }; then
  echo "[错误] 指定的本地 bixi-init-wrap 不存在或不可读: $LOCAL_INIT_WRAP" >&2
  exit 1
fi
if [ -n "$LOCAL_SELINUX_SO" ] && { [ ! -f "$LOCAL_SELINUX_SO" ] || [ ! -r "$LOCAL_SELINUX_SO" ]; }; then
  echo "[错误] 指定的本地 libbixi_selinux_compat.so 不存在或不可读: $LOCAL_SELINUX_SO" >&2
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
if { [ -z "$LOCAL_DAEMON" ] || [ -z "$LOCAL_CTL" ] || [ -z "$LOCAL_INIT_WRAP" ] || [ -z "$LOCAL_SELINUX_SO" ]; } && ! command -v curl >/dev/null 2>&1; then
  echo "[错误] 在线下载模式需要 curl（或通过离线参数提供全部产物）。" >&2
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

echo "==> 1. 下载并逐字节校验 v2.7 全部产物（守护进程 / 管理工具 / init 包装器 / SELinux 伪装库）"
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

INIT_WRAP_TMP="${TMP_WORK}/bixi-init-wrap"
if [ -n "$LOCAL_INIT_WRAP" ]; then
  cp -a "$LOCAL_INIT_WRAP" "$INIT_WRAP_TMP"
else
  curl -fSL --retry 3 --connect-timeout 15 -o "$INIT_WRAP_TMP" "$INIT_WRAP_URL"
fi
GOT_INIT_SHA="$(sha256sum "$INIT_WRAP_TMP" | awk '{print $1}')"
if [ "$GOT_INIT_SHA" != "$INIT_WRAP_SHA256" ]; then
  echo "[错误] bixi-init-wrap SHA-256 校验失败 (期望 $INIT_WRAP_SHA256, 实际 $GOT_INIT_SHA)" >&2
  exit 1
fi
python3 - "$INIT_WRAP_TMP" <<'PY'
import sys
b = open(sys.argv[1], "rb").read()
assert b[:4] == b"\x7fELF" and b[4] == 2 and b[18] == 0xb7, "非 AArch64 ELF64"
PY
echo "  [校验通过] bixi-init-wrap (${GOT_INIT_SHA:0:12}...)"

SELINUX_SO_TMP="${TMP_WORK}/libbixi_selinux_compat.so"
if [ -n "$LOCAL_SELINUX_SO" ]; then
  cp -a "$LOCAL_SELINUX_SO" "$SELINUX_SO_TMP"
else
  curl -fSL --retry 3 --connect-timeout 15 -o "$SELINUX_SO_TMP" "$SELINUX_SO_URL"
fi
GOT_SO_SHA="$(sha256sum "$SELINUX_SO_TMP" | awk '{print $1}')"
if [ "$GOT_SO_SHA" != "$SELINUX_SO_SHA256" ]; then
  echo "[错误] libbixi_selinux_compat.so SHA-256 校验失败 (期望 $SELINUX_SO_SHA256, 实际 $GOT_SO_SHA)" >&2
  exit 1
fi
python3 - "$SELINUX_SO_TMP" <<'PY'
import sys
b = open(sys.argv[1], "rb").read()
assert b[:4] == b"\x7fELF" and b[4] == 2 and b[18] == 0xb7 and b"libc.so\x00" in b and b"libc.so.6" not in b, "SELinux 伪装库 ABI 异常"
PY
echo "  [校验通过] libbixi_selinux_compat.so (${GOT_SO_SHA:0:12}...)"

if [ -n "$USER_KEYBOX" ]; then
  "$DAEMON_TMP" --validate-keybox "$USER_KEYBOX"
fi

echo "==> 2. 备份现有宿主机 KeyMint 与 Droidloom 配置"
mkdir -p "$BACKUP_DIR" "$ETC_DIR" "$STATE_DIR" "$LIB_DIR"
chmod 0700 "$STATE_DIR"
chmod 0755 "$LIB_DIR"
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
HAD_PREV_INIT_WRAP=0
if [ -f "$INIT_WRAP_BIN" ]; then
  cp -a "$INIT_WRAP_BIN" "${BACKUP_DIR}/bixi-init-wrap.${TS}"
  [ -f "${BACKUP_DIR}/bixi-init-wrap.orig" ] || cp -a "$INIT_WRAP_BIN" "${BACKUP_DIR}/bixi-init-wrap.orig"
  HAD_PREV_INIT_WRAP=1
fi
HAD_PREV_SELINUX_SO=0
if [ -f "$SELINUX_SO_BIN" ]; then
  cp -a "$SELINUX_SO_BIN" "${BACKUP_DIR}/libbixi_selinux_compat.so.${TS}"
  HAD_PREV_SELINUX_SO=1
fi
HAD_PREV_CMDLINE=0
if [ -f "$STOCK_CMDLINE" ]; then
  cp -a "$STOCK_CMDLINE" "${BACKUP_DIR}/cmdline.${TS}"
  HAD_PREV_CMDLINE=1
fi
HAD_PREV_OTACERTS=0
if [ -f "$STOCK_OTACERTS" ]; then
  cp -a "$STOCK_OTACERTS" "${BACKUP_DIR}/otacerts.zip.${TS}"
  HAD_PREV_OTACERTS=1
fi
HAD_PREV_APP_WIDGETS_XML=0
if [ -f "$STOCK_APP_WIDGETS_XML" ]; then
  cp -a "$STOCK_APP_WIDGETS_XML" "${BACKUP_DIR}/app_widgets.xml.${TS}"
  HAD_PREV_APP_WIDGETS_XML=1
fi
HAD_PREV_APP_WIDGETS_ORIG_XML=0
if [ -f "$APP_WIDGETS_ORIG_XML" ]; then
  cp -a "$APP_WIDGETS_ORIG_XML" "${BACKUP_DIR}/app_widgets.xml.orig.${TS}"
  HAD_PREV_APP_WIDGETS_ORIG_XML=1
fi
HAD_PREV_PIF_RUNTIME=0
if [ -f "$PIF_RUNTIME_CONF" ]; then
  cp -a "$PIF_RUNTIME_CONF" "${BACKUP_DIR}/pif_runtime.conf.${TS}"
  HAD_PREV_PIF_RUNTIME=1
fi
HAD_PREV_ROM_SIG_DER=0
if [ -f "$ROM_SIG_DER" ]; then
  cp -a "$ROM_SIG_DER" "${BACKUP_DIR}/rom_sig.der.${TS}"
  HAD_PREV_ROM_SIG_DER=1
fi
HAD_PREV_STOCK_PROPS_SNAP=0
if [ -d /etc/droidloom/stock-fp ]; then
  mkdir -p "${BACKUP_DIR}/stock_fp_props.${TS}"
  for pf in /etc/droidloom/stock-fp/*.prop; do
    [ -f "$pf" ] || continue
    cp -a "$pf" "${BACKUP_DIR}/stock_fp_props.${TS}/"
    HAD_PREV_STOCK_PROPS_SNAP=1
  done
fi
HAD_PREV_STEALTH_OFF=0
if [ -f "$STEALTH_OFF_FLAG" ]; then
  cp -a "$STEALTH_OFF_FLAG" "${BACKUP_DIR}/selinux-stealth.off.${TS}"
  HAD_PREV_STEALTH_OFF=1
fi
HAD_PREV_SERIALNO=0
if [ -f "$SERIALNO_FILE" ]; then
  cp -a "$SERIALNO_FILE" "${BACKUP_DIR}/serialno.${TS}"
  HAD_PREV_SERIALNO=1
fi
HAD_PREV_VENDOR_DLKM=0
if [ -f "$VENDOR_DLKM_PROP" ]; then
  cp -a "$VENDOR_DLKM_PROP" "${BACKUP_DIR}/vendor_dlkm.build.prop.${TS}"
  HAD_PREV_VENDOR_DLKM=1
fi
HAD_PREV_VENDOR_DLKM_ORIG=0
if [ -f "$VENDOR_DLKM_ORIG" ]; then
  cp -a "$VENDOR_DLKM_ORIG" "${BACKUP_DIR}/vendor_dlkm.build.prop.orig.${TS}"
  HAD_PREV_VENDOR_DLKM_ORIG=1
fi
HAD_PREV_VENDOR_DLKM_FLAG=0
if [ -f "$VENDOR_DLKM_FLAG" ]; then
  cp -a "$VENDOR_DLKM_FLAG" "${BACKUP_DIR}/vendor_dlkm_managed.flag.${TS}"
  HAD_PREV_VENDOR_DLKM_FLAG=1
fi
HAD_PREV_VENDOR_PROP=0
if [ -f "$VENDOR_PROP" ]; then
  cp -a "$VENDOR_PROP" "${BACKUP_DIR}/vendor.build.prop.${TS}"
  HAD_PREV_VENDOR_PROP=1
fi
HAD_PREV_VENDOR_PROP_ORIG=0
if [ -f "$VENDOR_PROP_ORIG" ]; then
  cp -a "$VENDOR_PROP_ORIG" "${BACKUP_DIR}/vendor.build.prop.orig.${TS}"
  HAD_PREV_VENDOR_PROP_ORIG=1
fi
HAD_PREV_CONFIG=0
if [ -f "$CONFIG_TOML" ]; then
  cp -a "$CONFIG_TOML" "${BACKUP_DIR}/config.toml.${TS}"
  HAD_PREV_CONFIG=1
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
  if [ "$HAD_PREV_INIT_WRAP" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/bixi-init-wrap.${TS}" "$INIT_WRAP_BIN" 2>/dev/null || true
    chmod 0755 "$INIT_WRAP_BIN" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_SELINUX_SO" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/libbixi_selinux_compat.so.${TS}" "$SELINUX_SO_BIN" 2>/dev/null || true
    chmod 0755 "$SELINUX_SO_BIN" 2>/dev/null || true
  else
    rm -f "$SELINUX_SO_BIN" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_CMDLINE" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/cmdline.${TS}" "$STOCK_CMDLINE" 2>/dev/null || true
  else
    rm -f "$STOCK_CMDLINE" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_OTACERTS" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/otacerts.zip.${TS}" "$STOCK_OTACERTS" 2>/dev/null || true
  else
    rm -f "$STOCK_OTACERTS" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_APP_WIDGETS_XML" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/app_widgets.xml.${TS}" "$STOCK_APP_WIDGETS_XML" 2>/dev/null || true
  else
    rm -f "$STOCK_APP_WIDGETS_XML" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_APP_WIDGETS_ORIG_XML" -eq 1 ]; then
    mkdir -p "${BACKUP_DIR}/stock-fp-orig" 2>/dev/null || true
    cp -a "${BACKUP_DIR}/app_widgets.xml.orig.${TS}" "$APP_WIDGETS_ORIG_XML" 2>/dev/null || true
  else
    rm -f "$APP_WIDGETS_ORIG_XML" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_PIF_RUNTIME" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/pif_runtime.conf.${TS}" "$PIF_RUNTIME_CONF" 2>/dev/null || true
  else
    rm -f "$PIF_RUNTIME_CONF" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_ROM_SIG_DER" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/rom_sig.der.${TS}" "$ROM_SIG_DER" 2>/dev/null || true
  else
    rm -f "$ROM_SIG_DER" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_STOCK_PROPS_SNAP" -eq 1 ] && [ -d "${BACKUP_DIR}/stock_fp_props.${TS}" ] && [ -d /etc/droidloom/stock-fp ]; then
    for pf in "${BACKUP_DIR}/stock_fp_props.${TS}"/*.prop; do
      [ -f "$pf" ] || continue
      cp -a "$pf" "/etc/droidloom/stock-fp/$(basename "$pf")" 2>/dev/null || true
    done
  fi
  if [ "$HAD_PREV_STEALTH_OFF" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/selinux-stealth.off.${TS}" "$STEALTH_OFF_FLAG" 2>/dev/null || true
  else
    rm -f "$STEALTH_OFF_FLAG" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_SERIALNO" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/serialno.${TS}" "$SERIALNO_FILE" 2>/dev/null || true
    chmod 0600 "$SERIALNO_FILE" 2>/dev/null || true
  else
    rm -f "$SERIALNO_FILE" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_VENDOR_DLKM" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/vendor_dlkm.build.prop.${TS}" "$VENDOR_DLKM_PROP" 2>/dev/null || true
  else
    rm -f "$VENDOR_DLKM_PROP" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_VENDOR_DLKM_ORIG" -eq 1 ]; then
    mkdir -p "${BACKUP_DIR}/stock-fp-orig" 2>/dev/null || true
    cp -a "${BACKUP_DIR}/vendor_dlkm.build.prop.orig.${TS}" "$VENDOR_DLKM_ORIG" 2>/dev/null || true
  else
    rm -f "$VENDOR_DLKM_ORIG" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_VENDOR_DLKM_FLAG" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/vendor_dlkm_managed.flag.${TS}" "$VENDOR_DLKM_FLAG" 2>/dev/null || true
  else
    rm -f "$VENDOR_DLKM_FLAG" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_VENDOR_PROP" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/vendor.build.prop.${TS}" "$VENDOR_PROP" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_VENDOR_PROP_ORIG" -eq 1 ]; then
    mkdir -p "${BACKUP_DIR}/stock-fp-orig" 2>/dev/null || true
    cp -a "${BACKUP_DIR}/vendor.build.prop.orig.${TS}" "$VENDOR_PROP_ORIG" 2>/dev/null || true
  else
    rm -f "$VENDOR_PROP_ORIG" 2>/dev/null || true
  fi
  if [ "$HAD_PREV_CONFIG" -eq 1 ]; then
    cp -a "${BACKUP_DIR}/config.toml.${TS}" "$CONFIG_TOML" 2>/dev/null || true
    chmod 0600 "$CONFIG_TOML" 2>/dev/null || true
  else
    rm -f "$CONFIG_TOML" 2>/dev/null || true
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
# Xiaomi MIX Flip 2 (bixi) 宿主机原生 AOSP KeyMint 配置 (v2.7)
[trust]
vb_hash = "${VBMETA_DIGEST}"
security_patch = "auto"
attestation_version = 300
include_module_hash = false

[attestation_ids]
brand = "Xiaomi"
device = "bixi"
product = "bixi"
manufacturer = "Xiaomi"
model = "2505APX7BC"
EOF
  install -m 0600 -o root -g root "${TMP_WORK}/config.toml" "${CONFIG_TOML}.new"
  mv -f "${CONFIG_TOML}.new" "$CONFIG_TOML"
else
  python3 - "$CONFIG_TOML" "${USER_VBMETA:+${VBMETA_DIGEST}}" <<'PY'
import os, re, sys, tomllib
p, opt_digest = sys.argv[1], sys.argv[2]
txt = open(p, encoding="utf-8").read()
parsed = tomllib.loads(txt)
trust_tbl = parsed.get("trust") if isinstance(parsed.get("trust"), dict) else {}

updates: dict[str, str] = {}
if opt_digest:
    updates["vb_hash"] = f'"{opt_digest}"'
if "attestation_version" not in trust_tbl:
    updates["attestation_version"] = "300"
if "include_module_hash" not in trust_tbl:
    updates["include_module_hash"] = "false"

if not updates:
    sys.exit(0)

lines = txt.splitlines(keepends=True)
if lines and not lines[-1].endswith("\n"):
    lines[-1] += "\n"
header_re = re.compile(r"^[ \t]*(\[\[?)([A-Za-z0-9_.-]+)(\]\]?)[ \t]*(?:#.*)?$")
key_re = re.compile(r"^([ \t]*)([A-Za-z0-9_-]+)([ \t]*=[ \t]*)(.*)$")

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
rem = dict(updates)
for line in lines:
    stripped = line.rstrip("\r\n")
    hm = header_re.match(stripped)
    if hm:
        if in_trust and rem:
            for k, v in rem.items():
                out.append(f"{k} = {v}\n")
            rem.clear()
        in_trust = (hm.group(1) == "[" and hm.group(3) == "]" and hm.group(2) == "trust")
        if in_trust:
            seen_trust = True
        out.append(line)
        continue
    if in_trust and rem:
        km = key_re.match(stripped)
        if km and km.group(2) in rem:
            k = km.group(2)
            v = rem.pop(k)
            c = split_comment(km.group(4))
            out.append(f"{km.group(1)}{k}{km.group(3)}{v}{c}\n")
            continue
    out.append(line)

if in_trust and rem:
    for k, v in rem.items():
        out.append(f"{k} = {v}\n")
elif not seen_trust and rem:
    if out and out[-1].strip():
        out.append("\n")
    out.append("[trust]\n")
    for k, v in rem.items():
        out.append(f"{k} = {v}\n")

new_txt = "".join(out)
tomllib.loads(new_txt)
tmp = p + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(new_txt)
os.chmod(tmp, 0o600)
os.replace(tmp, p)
PY
fi

echo "==> 4. 安装宿主机二进制、管理工具、SELinux 伪装库、init 包装器与 systemd socket/service"
install -m 0755 -o root -g root "$DAEMON_TMP" "${DAEMON_BIN}.new"
mv -f "${DAEMON_BIN}.new" "$DAEMON_BIN"
install -m 0755 -o root -g root "$CTL_TMP" "${CTL_BIN}.new"
mv -f "${CTL_BIN}.new" "$CTL_BIN"
install -m 0755 -o root -g root "$SELINUX_SO_TMP" "${SELINUX_SO_BIN}.new"
mv -f "${SELINUX_SO_BIN}.new" "$SELINUX_SO_BIN"

CELL_ANDROID_INIT="$(python3 -c 'import json; print(json.load(open("/etc/droidloom/cell.json", encoding="utf-8")).get("android_init") or "")' 2>/dev/null || true)"
if [ "$CELL_ANDROID_INIT" = "$INIT_WRAP_BIN" ] && [ -d /etc/droidloom/stock-fp ]; then
  install -m 0755 -o root -g root "$INIT_WRAP_TMP" "${INIT_WRAP_BIN}.new"
  mv -f "${INIT_WRAP_BIN}.new" "$INIT_WRAP_BIN"
  echo "  [已升级] v2.6 静态 PID 1 挂载包装器 -> $INIT_WRAP_BIN"
else
  echo "  [跳过] cell.json android_init (${CELL_ANDROID_INIT:-空}) 非 $INIT_WRAP_BIN，保持原有 init 不变"
fi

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

echo "==> 6. 更新 /etc/droidloom/droidloom-framework.rc、cell.json 与 v2.7 双层隔离隐身增强"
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
print(f"  [OK] cell.json 更新完成（共保留 {len(overrides)} 条 android_file_overrides）")
PY

if [ "$ENABLE_STEALTH" -eq 1 ]; then
  echo "==> 6.5 启用 v2.7 双层隔离隐身增强（原厂 Xiaomi/bixi 全局 + 进程内定向 PIF 隔离 + PackageInfo ROM 签名伪装 + 穿透 Linker Namespace 的 ART JNI 修补 + 硬件 Keystore 特性 XML）"
  "$CTL_BIN" stealth on
fi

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
echo "[OK] 宿主机原生 AOSP KeyMint (v2.7.0，原厂 Xiaomi/bixi 全局 + 进程内定向 PIF 隔离 + ROM 签名伪装 + ELF 穿透 ART JNI) 已部署并探活通过！"
echo "  1. 请在当前桌面终端执行一次普通用户重启让容器加载 v2.7 增强: droidloomctl restart"
echo "  2. 容器重启后免重启刷新 GMS/Play 缓存并测三绿:               sudo bixi-keymint-ctl clear-gms"
echo "  3. 免重启 5 秒对照切换进程内 PIF / ROM 签名开关:             sudo bixi-keymint-ctl pif-mode isolate|off  /  rom-sig on|off"
echo "  4. 如需一键完全回滚至初始状态:                               sudo bash $0 --rollback"
