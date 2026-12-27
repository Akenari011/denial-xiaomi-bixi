#!/usr/bin/env bash
set -euo pipefail
BASE="https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-power-opt-v2"
SHA="4eccff8f305352809f172224780ef5d554b711d091d9b23914f3bf39c5b53683"
TMP=$(mktemp -d /tmp/bixi-fp22.XXXXXX)
trap 'rm -rf "$TMP"' EXIT

echo "==> 0. 清理可能卡死的旧独立 list 进程"
pkill -9 -f 'gf3626-qtee-worker list' 2>/dev/null || true

echo "==> 1. 下载并校验 gf3626-qtee-worker v2.1"
curl -fLsS "$BASE/gf3626-qtee-worker-v21" -o "$TMP/worker"
echo "$SHA  $TMP/worker" | sha256sum -c -

FP80=/usr/lib/bixi/fprint80/gf3626-qtee-worker
SYS=/usr/lib/phonewave-fingerprint/gf3626-qtee-worker

echo "==> 2. 同步安装到 fprint80 绑定源与系统路径 (统一 inode)"
if [ -d /usr/lib/bixi/fprint80 ]; then
  [ -f "$FP80.bak-pre-v21" ] || [ ! -f "$FP80" ] || cp -a "$FP80" "$FP80.bak-pre-v21"
  install -m 0755 "$TMP/worker" "$FP80.new"
  mv -f "$FP80.new" "$FP80"
  ln -f "$FP80" "$SYS"
else
  install -m 0755 "$TMP/worker" "$SYS.new"
  mv -f "$SYS.new" "$SYS"
fi
stat -c '  inode=%i path=%n' "$SYS" ${FP80:+"$FP80"} 2>/dev/null || true

echo "==> 3. 核查并补齐双端 CAP_SYS_PTRACE 权限 (不缩减 fprintd 原权限)"
mkdir -p /etc/systemd/system/gf3626-qtee-resident.service.d
cat > /etc/systemd/system/gf3626-qtee-resident.service.d/10-cap-ptrace.conf <<'EOF'
[Service]
CapabilityBoundingSet=CAP_SYS_PTRACE
EOF

FPRINTD_CAPS=$(systemctl show -p CapabilityBoundingSet --value fprintd.service 2>/dev/null || true)
echo "  fprintd 原 CapabilityBoundingSet: ${FPRINTD_CAPS:-<空/未设>}"
if [ -n "$FPRINTD_CAPS" ] && ! echo "$FPRINTD_CAPS" | grep -qiw cap_sys_ptrace; then
  mkdir -p /etc/systemd/system/fprintd.service.d
  cat > /etc/systemd/system/fprintd.service.d/10-cap-ptrace.conf <<EOF
[Service]
CapabilityBoundingSet=$FPRINTD_CAPS CAP_SYS_PTRACE
EOF
  echo "  [已追加] fprintd.service CAP_SYS_PTRACE"
fi

systemctl daemon-reload
systemctl restart gf3626-qtee-resident.service fprintd.service

echo "==> 4. 空闲 5 秒后状态 (应显示 powered down)"
sleep 5
systemctl status gf3626-qtee-resident.service --no-pager | grep -E "Active:|Status:" || true

echo "==> 5. 唤醒测试: worker list + fprintd-list a (均带强杀超时，永不卡死)"
timeout -k 2 8 "$SYS" list || echo "  [worker list exit=$?]"
timeout -k 2 8 fprintd-list a 2>&1 || echo "  [fprintd-list exit=$?]"

echo "==> 6. 再静置 5 秒后核验自动断电与 3 秒中断归零"
sleep 5
systemctl status gf3626-qtee-resident.service --no-pager | grep -E "Active:|Status:" || true
read_irq() { awk -v pat="$1" '$0~pat{s=0; for(i=2;i<=9;i++) s+=$i; t+=s} END{print t+0}' /proc/interrupts; }
f1=$(read_irq fingerprint); sleep 3; f2=$(read_irq fingerprint)
echo "  [3秒指纹中断增量] fingerprint=$((f2-f1))"
journalctl -u gf3626-qtee-resident -n 10 --no-pager
