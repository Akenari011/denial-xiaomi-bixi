#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) steinerd_v6 免重启原子热更新脚本
# 修复暗处亮度突然拉满/卡在高亮问题：
# 1) 移除 back_light_lux/front_light_lux 暗处 <=1.0 误判占位符导致错读非 CRGB 通道的致命 Bug
# 2) 按真机暗处实测 (br=8688 -> 18.5 lux) 重新标定内屏 OLED 动态漏光扣除 (2.0 + 62.0 * (br/16383)^2)
# 3) 展开态暗室 (front_eff < 25 lux) 100% 屏蔽后盖光感助推，双流按触发源严格隔离防交叉自我确认
# 4) RawLightFilter 亮屏高值 (>250 lux) 首帧采用两帧 min 确认，彻底拦截上电瞬间单帧尖峰
# 绝不触碰 Slot B / persist / braun / KeyMint / gf3626 / HiFi.conf / 内核镜像。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
STEINERD_SHA="21d37a071516d665266b3f7af981de9010a0b0a377cfea355641ab97937f6d7b"

TMP="$(mktemp -d /tmp/bixi-steinerd-v6.XXXXXX)"
TMP_BIN="/usr/bin/.steinerd.v6.tmp.$$"
trap 'rm -rf "$TMP" "$TMP_BIN"' EXIT

braun_before="missing"
[ -f /usr/bin/braun ] && braun_before="$(sha256sum /usr/bin/braun | awk '{print substr($1,1,12)}')"

echo "==> 1. 下载并校验 steinerd_v6"
curl -fSL --retry 3 --connect-timeout 15 -o "$TMP/steinerd_v6" "${BASE_URL}/steinerd_v6"
got="$(sha256sum "$TMP/steinerd_v6" | awk '{print $1}')"
if [ "$got" != "$STEINERD_SHA" ]; then
  echo "错误: steinerd_v6 SHA-256 校验失败 (期望 $STEINERD_SHA, 实际 $got)" >&2
  exit 1
fi
echo "  [校验通过] steinerd_v6 (${got:0:12}...)"

echo "==> 2. 备份并原子更新 /usr/bin/steinerd"
TS="$(date +%Y%m%d_%H%M%S)"
mkdir -p /var/backups
BACKUP_BIN="/var/backups/steinerd.before_v6_${TS}"
if [ -f /usr/bin/steinerd ]; then
  cp -a /usr/bin/steinerd "$BACKUP_BIN"
fi

rollback() {
  echo "!! 新版 steinerd_v6 启动异常，正在自动回滚旧版 /usr/bin/steinerd !!" >&2
  if [ -f "$BACKUP_BIN" ]; then
    install -m 0755 -o root -g root "$BACKUP_BIN" "$TMP_BIN"
    mv -f "$TMP_BIN" /usr/bin/steinerd
    sync
    systemctl restart steinerd.service || true
    sleep 1.5
    echo "  [回滚后状态] steinerd=$(systemctl is-active steinerd.service || true)" >&2
  fi
  exit 1
}

install -m 0755 -o root -g root "$TMP/steinerd_v6" "$TMP_BIN"
mv -f "$TMP_BIN" /usr/bin/steinerd
sync

echo "==> 3. 重启 steinerd.service 并核验健康状态（失败自动回滚）"
if ! systemctl restart steinerd.service; then
  rollback
fi
sleep 2.0
if ! systemctl is-active --quiet steinerd.service; then
  rollback
fi

echo "  [状态] steinerd=$(systemctl is-active steinerd.service)"
steinerctl status 2>&1 | grep -E '^(HasLight|Light|Near|Orientation)=' || true
for bl in /sys/class/backlight/*; do
  [ -d "$bl" ] || continue
  echo "  $(basename "$bl"): brightness=$(cat "$bl/brightness" 2>/dev/null)"
done

braun_after="missing"
[ -f /usr/bin/braun ] && braun_after="$(sha256sum /usr/bin/braun | awk '{print substr($1,1,12)}')"
echo "  [完好性校验] steinerd=$(sha256sum /usr/bin/steinerd | awk '{print substr($1,1,12)}') braun=${braun_before}->${braun_after}"
echo "=== steinerd_v6 热更新完成！ ==="
