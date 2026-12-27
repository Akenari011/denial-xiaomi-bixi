#!/usr/bin/env bash
set -euo pipefail

echo "==> 1. 先查看上次 fprintd 探测失败日志"
journalctl -u fprintd -n 20 --no-pager || true
journalctl -u gf3626-qtee-resident -n 80 --no-pager | grep -v "gf3626-storage" | tail -n 15 || true

echo "==> 2. 备份并移除多余的 80/81-bixi.conf 单文件 BindReadOnlyPaths (系统路径已是最新 v2.1)"
mkdir -p /var/backups/fp-dropins
for f in /etc/systemd/system/gf3626-qtee-resident.service.d/80-bixi.conf \
         /etc/systemd/system/fprintd.service.d/81-bixi.conf; do
  if [ -f "$f" ]; then
    mv -f "$f" "/var/backups/fp-dropins/$(basename "$(dirname "$f")")_$(basename "$f")"
    echo "  [已移走备份] $f"
  fi
done

echo "==> 3. 重新加载并依次重启 gf3626-qtee-resident -> fprintd"
systemctl daemon-reload
systemctl restart gf3626-qtee-resident.service
systemctl restart fprintd.service
sleep 1

echo "==> 4. 实测 fprintd-list a (验证 fprintd 端到端识别指纹设备与两枚指纹)"
timeout -k 2 10 fprintd-list a 2>&1 || echo "  [fprintd-list exit=$?]"

echo "==> 5. 静置 5 秒验证空闲自动断电 + 3 秒中断归零"
sleep 5
systemctl status gf3626-qtee-resident.service --no-pager | grep -E "Active:|Status:" || true
read_irq() { awk -v pat="$1" '$0~pat{s=0; for(i=2;i<=9;i++) s+=$i; t+=s} END{print t+0}' /proc/interrupts; }
f1=$(read_irq fingerprint); sleep 3; f2=$(read_irq fingerprint)
echo "  [3秒指纹中断增量] fingerprint=$((f2-f1))"

echo "==> 6. 若仍有异常，打印 fprintd 与 resident 关键日志"
journalctl -u fprintd -n 15 --no-pager || true
journalctl -u gf3626-qtee-resident -n 80 --no-pager | grep -v "gf3626-storage" | tail -n 10 || true
