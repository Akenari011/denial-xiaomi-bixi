#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) 突发无服务 & 开关飞行模式后仅 4G 现场只读脱敏诊断脚本
# 绝不修改系统配置，自动脱敏 IMEI/IMSI/ICCID/手机号/公网IP。
set -euo pipefail

redact() {
  sed -E \
    -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<IP>/g' \
    -e 's/[0-9]{11,}/<ID>/g' \
    -e 's/\+[0-9]{7,}/<TEL>/g' \
    -e 's/(Number|Imei|Imsi|Iccid)([^"]*)"[^"]*"/\1\2"<REDACTED>"/gi'
}

echo "=== 1. 内核基带 / MPSS / SSR / QRTR / IPA / RMNET 异常日志 ==="
dmesg -T | grep -iE "modem|mpss|remoteproc|ssr|crash|fatal|qcom_q6v5|ipa|rmnet|qrtr|mhi|sim|uim|err|reset|timeout" | tail -n 60 | redact || true

echo ""
echo "=== 2. 蜂窝相关服务状态 ==="
for svc in dmail calls-manager rmtfs tqftpserv tqftpserv-stock pd-mapper qrtr-ns bixi-ssgtzd bixi-openwrt bixi-owrt-bridge; do
  if systemctl list-unit-files "${svc}.service" >/dev/null 2>&1; then
    printf "  %-22s %s\n" "$svc" "$(systemctl is-active "${svc}.service" 2>/dev/null || true)"
  fi
done

echo ""
echo "=== 3. dmail D-Bus 当前属性 (脱敏) ==="
if command -v busctl >/dev/null 2>&1; then
  busctl introspect org.dmail /org/dmail 2>&1 \
    | grep -E "property|org\.dmail\.(Modem1|Data1)" | redact || true
fi
ip -br link show 2>&1 | grep -iE "rmnet|wwan|ccmni" | redact || true

echo ""
echo "=== 4. dmail / rmtfs / tqftpserv / pd-mapper / qrtr-ns 最近 40 分钟日志 ==="
journalctl --since "40 minutes ago" -u dmail -u calls-manager -u rmtfs -u tqftpserv -u tqftpserv-stock -u pd-mapper -u qrtr-ns --no-pager 2>&1 \
  | tail -n 150 | redact || true

echo ""
echo "=== 5. QMI NAS 实时服务系统 / 模式偏好 / RF 频段 / 信号强度 (只读) ==="
if command -v qmicli >/dev/null 2>&1; then
  timeout 5 qmicli -p -d qrtr://0 --nas-get-serving-system 2>&1 | redact || true
  timeout 5 qmicli -p -d qrtr://0 --nas-get-system-selection-preference 2>&1 | redact || true
  timeout 5 qmicli -p -d qrtr://0 --nas-get-rf-band-info 2>&1 | redact || true
  timeout 5 qmicli -p -d qrtr://0 --nas-get-signal-strength 2>&1 | redact || true
  timeout 5 qmicli -p -d qrtr://0 --dms-get-operating-mode 2>&1 | redact || true
else
  echo "  (系统未安装 qmicli)"
fi
