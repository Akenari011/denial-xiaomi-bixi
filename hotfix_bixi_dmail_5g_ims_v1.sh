#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) dmail 5G SA + 双卡 VoNR/VoLTE 稳定性原子热更新脚本 (v1)
# 基于 bixi-dmail-fix (62c6d70) + 二轮独立终审 APPROVE 全量修复：
# 1) 缩短无 bearer 时的 VOICE_CENTRIC 唤醒窗至 45s（主卡新 bearer 90s / 副卡冷启动新 bearer 240s），
#    彻底根治 IMS 卡顿时把 5G SA 反复锁死在 4G LTE 长达 10 分钟的问题；
# 2) 新增单卡僵尸 IMS 承载按 subscription 优雅回收（发 DCM_DOWN + 停 WDS，60s/120s/300s 退避），
#    不拆 rmnet_ims0/DCM、绝不连坐杀掉另一张正常副卡；
# 3) 消除 Reconnect 2s 间隙 Off->Registering 乒乓导致的脱网与 5GMM cause 9 断流，并加入静默重建熔断；
# 4) 补齐副卡 Attempt 调度、IMSA2 断开同步、按 slot 精准 WakeReason、飞行模式门控及 999 占位码过滤。
# 绝不触碰 Slot B / persist / 内核 / Droidloom / KeyMint / gf3626 / steinerd / braun / HiFi.conf。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
DMAIL_BIN_NAME="dmail_bixi_5g_ims_v1"
DMAIL_SHA="743f2d4c2d54e1bf05fc00f6bef7817a636c92a5b38fe2cf0ea689424adaa05b"

TMP="$(mktemp -d /tmp/bixi-dmail-v1.XXXXXX)"
TMP_BIN="/usr/bin/.dmail.5g_ims_v1.tmp.$$"
trap 'rm -rf "$TMP" "$TMP_BIN"' EXIT

steiner_before="missing"
if [ -f /usr/bin/steinerd ]; then
  steiner_before="$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}')"
fi

echo "==> 1. 下载并逐字节校验 ${DMAIL_BIN_NAME}"
curl -fSL --retry 3 --connect-timeout 15 -o "$TMP/${DMAIL_BIN_NAME}" "${BASE_URL}/${DMAIL_BIN_NAME}"
got="$(sha256sum "$TMP/${DMAIL_BIN_NAME}" | awk '{print $1}')"
if [ "$got" != "$DMAIL_SHA" ]; then
  echo "错误: ${DMAIL_BIN_NAME} SHA-256 校验失败 (期望 $DMAIL_SHA, 实际 $got)" >&2
  exit 1
fi
echo "  [校验通过] ${DMAIL_BIN_NAME} (${got:0:12}...)"

echo "==> 2. 预检动态库与目标架构"
chmod 0755 "$TMP/${DMAIL_BIN_NAME}"
if command -v ldd >/dev/null 2>&1; then
  ldd_out="$(ldd "$TMP/${DMAIL_BIN_NAME}" 2>&1 || true)"
  case "$ldd_out" in
    *"not found"*)
      echo "错误: 动态库预检失败，拒绝安装：" >&2
      echo "$ldd_out" >&2
      exit 1
      ;;
  esac
  echo "  [预检通过] 所需动态库全部就绪"
fi

echo "==> 3. 备份原版 /usr/bin/dmail 并原子替换"
TS="$(date +%Y%m%d_%H%M%S)"
mkdir -p /var/backups
BACKUP_BIN="/var/backups/dmail.before_5g_ims_v1_${TS}"
ORIG_BACKUP="/var/backups/dmail.before_5g_ims_v1"
if [ -f /usr/bin/dmail ]; then
  cp -a /usr/bin/dmail "$BACKUP_BIN"
  if [ ! -f "$ORIG_BACKUP" ]; then
    cp -a /usr/bin/dmail "$ORIG_BACKUP"
  fi
  echo "  [已备份] $BACKUP_BIN"
fi

rollback() {
  echo "!! 新版 dmail 启动或稳定性检查失败，正在自动原子回滚旧版 !!" >&2
  if [ -f "$BACKUP_BIN" ]; then
    systemctl stop dmail.service 2>/dev/null || true
    install -m 0755 -o root -g root "$BACKUP_BIN" "$TMP_BIN"
    mv -f "$TMP_BIN" /usr/bin/dmail
    sync
    systemctl start dmail.service || true
    sleep 2
    echo "  [回滚后状态] dmail=$(systemctl is-active dmail.service || true)" >&2
  fi
  exit 1
}

systemctl stop dmail.service 2>/dev/null || true
install -m 0755 -o root -g root "$TMP/${DMAIL_BIN_NAME}" "$TMP_BIN"
mv -f "$TMP_BIN" /usr/bin/dmail
sync

echo "==> 4. 启动新版 dmail 并执行连续存活健康检查"
if ! systemctl start dmail.service; then
  rollback
fi
sleep 2
if [ "$(systemctl is-active dmail.service 2>/dev/null || true)" != "active" ]; then
  rollback
fi
pid1="$(systemctl show -p MainPID --value dmail.service 2>/dev/null || echo 0)"
if [ -z "$pid1" ] || [ "$pid1" = "0" ]; then
  rollback
fi
sleep 4
if [ "$(systemctl is-active dmail.service 2>/dev/null || true)" != "active" ]; then
  rollback
fi
pid2="$(systemctl show -p MainPID --value dmail.service 2>/dev/null || echo 0)"
if [ "$pid1" != "$pid2" ]; then
  echo "错误: dmail MainPID 发生变化 ($pid1 -> $pid2)，疑似闪退重启" >&2
  rollback
fi
echo "  [存活通过] dmail.service active (MainPID=${pid2})"

echo "==> 5. 输出实机验收日志"
sleep 4
REPORT="/home/a/Downloads/bixi_dmail_5g_ims_v1_verify.txt"
if [ -d /home/a/Downloads ]; then
  {
    echo "=== 1. /usr/bin/dmail 哈希与服务状态 ==="
    sha256sum /usr/bin/dmail
    systemctl status dmail.service --no-pager -l 2>&1 | sed -n '1,20p' || true
    echo "=== 2. dmailctl status ==="
    dmailctl status 2>&1 || true
    echo "=== 3. dmail 启动后日志 ==="
    journalctl -u dmail.service -n 45 --no-pager 2>&1 || true
  } > "$REPORT"
  if id -u a >/dev/null 2>&1; then
    chown a:a "$REPORT" 2>/dev/null || true
  fi
  echo "  [已保存验收日志] $REPORT"
fi

steiner_after="missing"
if [ -f /usr/bin/steinerd ]; then
  steiner_after="$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}')"
fi
echo "  [保护核验] steinerd before=${steiner_before} after=${steiner_after}"
echo ""
echo "[OK] 新版 dmail (5G SA + 双卡 VoNR/VoLTE 修复版) 已上线运行！"
echo "  注：如需一键回滚旧版，执行："
echo "  sudo systemctl stop dmail.service && sudo install -m 0755 -o root -g root ${ORIG_BACKUP} /usr/bin/dmail && sudo systemctl start dmail.service"
