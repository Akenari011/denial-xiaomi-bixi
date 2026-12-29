#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) SC8541 原厂级提速电荷泵模块免重启热更新脚本 (v1)
# - 对齐 bixi 原厂设备树 vstep_para (+200/+160/+140/+80/+40/+20 mV) + vstep_para_ex 临近 CV 逐级刹车
# - CC 提速期 700ms 闭环周期 + 开泵 150ms 首拍零空等 + 280mV 起泵偏置 + 1400mA 提前并入副泵
# - 100% 保留现有 45C 电芯温控 / 4595/4615mV 过压保护 / TDIE 90C / 单泵 120mV 步长封顶
# - 绝不触碰 Slot B / persist / 内核镜像 / Droidloom / KeyMint / dmail / steinerd / braun / gf3626
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "[错误] 请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/power-opt-v2"
SHA_740PLUS="51fcf172953f078935f20221c9feaa77f2aade0ead78faed835b29a5ec687618"
SHA_908="9568c92f1eab19495c7def3b22067541118f8e0b9a93de8ac3e9aec4d0705695"

PERSIST=1
DO_ROLLBACK=0
while [ $# -gt 0 ]; do
  case "$1" in
    --temp-only)
      PERSIST=0
      shift
      ;;
    --rollback)
      DO_ROLLBACK=1
      shift
      ;;
    *)
      echo "用法: sudo $0 [--temp-only] [--rollback]" >&2
      exit 2
      ;;
  esac
done

KREL="$(uname -r)"
MOD_DIR="/usr/lib/modules/${KREL}/kernel/drivers/power/supply"
BACKUP_DIR="/var/backups/bixi-sc8541"
REPORT="/home/a/Downloads/bixi_sc8541_fast_v1_verify.txt"

find_orig_backup() {
  local cand
  for cand in \
    "${BACKUP_DIR}/sc8541_charger.${KREL}.orig.ko.zst" \
    "${BACKUP_DIR}/sc8541_charger.${KREL}.orig.ko.xz" \
    "${BACKUP_DIR}/sc8541_charger.${KREL}.orig.ko"; do
    if [ -f "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

find_installed_mod() {
  local cand
  for cand in \
    "${MOD_DIR}/sc8541_charger.ko.zst" \
    "${MOD_DIR}/sc8541_charger.ko.xz" \
    "${MOD_DIR}/sc8541_charger.ko"; do
    if [ -f "$cand" ]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

restore_mod_from_backup() {
  local orig_file="$1"
  local ext="" target="" tmp_dst="" other=""
  case "$orig_file" in
    *.ko.zst) ext="ko.zst" ;;
    *.ko.xz)  ext="ko.xz" ;;
    *.ko)     ext="ko" ;;
    *)        return 1 ;;
  esac
  if [ ! -d "$MOD_DIR" ]; then
    return 1
  fi
  target="${MOD_DIR}/sc8541_charger.${ext}"
  tmp_dst="${MOD_DIR}/.sc8541_charger.restore.$$.${ext}"
  install -m 0644 -o root -g root "$orig_file" "$tmp_dst"
  mv -f "$tmp_dst" "$target"
  for other in "${MOD_DIR}/sc8541_charger.ko" "${MOD_DIR}/sc8541_charger.ko.zst" "${MOD_DIR}/sc8541_charger.ko.xz"; do
    if [ "$other" != "$target" ]; then
      rm -f "$other"
    fi
  done
  depmod -a "$KREL"
  return 0
}

check_dual_pumps_bound() {
  local m_dev="" s_dev=""
  m_dev="$(compgen -G '/sys/bus/i2c/drivers/sc8541-charger/*-006a' | sed -n '1p' || true)"
  s_dev="$(compgen -G '/sys/bus/i2c/drivers/sc8541-charger/*-006c' | sed -n '1p' || true)"
  if [ -z "$m_dev" ] || [ -z "$s_dev" ]; then
    return 1
  fi
  echo "  [双泵探活通过] $(basename "$m_dev") (master) 与 $(basename "$s_dev") (slave) 均已绑定运行！"
  return 0
}

if [ "$DO_ROLLBACK" -eq 1 ]; then
  echo "==> 回滚 sc8541_charger 至原版模块 (uname=${KREL})"
  ORIG_FILE="$(find_orig_backup || true)"
  if [ -z "$ORIG_FILE" ]; then
    echo "[错误] 未找到 ${KREL} 的原版备份模块。" >&2
    exit 1
  fi
  if [ -d /sys/module/sc8541_charger ]; then
    modprobe -r sc8541_charger 2>/dev/null || rmmod sc8541_charger 2>/dev/null || true
    sleep 1
  fi
  if [ -d /sys/module/sc8541_charger ]; then
    echo "[错误] 旧版 sc8541_charger 模块无法卸载，停止回滚以防不一致。" >&2
    exit 1
  fi
  restore_mod_from_backup "$ORIG_FILE"
  modprobe xiaomi_mca_chg 2>/dev/null || true
  modprobe sc8541_charger
  sleep 1
  if ! check_dual_pumps_bound; then
    echo "[警告] 原版 sc8541_charger 已重载，但双泵 (*-006a/*-006c) 未全部绑定，请查看 dmesg。" >&2
    exit 1
  fi
  echo "[OK] 已回滚并重新加载原版 sc8541_charger！"
  exit 0
fi

case "$KREL" in
  "7.4.0+")
    KO_NAME="sc8541_charger_fast_v1_7.4.0+.ko"
    KO_SHA="$SHA_740PLUS"
    ;;
  "7.4.0-devices908-bixi")
    KO_NAME="sc8541_charger_fast_v1_7.4.0-devices908-bixi.ko"
    KO_SHA="$SHA_908"
    ;;
  *)
    echo "[错误] 当前内核版本 ${KREL} 暂无预编匹配模块（仅支持 7.4.0+ 与 7.4.0-devices908-bixi），拒绝强加载。" >&2
    exit 1
    ;;
esac

TMP="$(mktemp -d /tmp/bixi-sc8541-v1.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

echo "==> 1. 下载并逐字节校验 ${KO_NAME} (目标内核: ${KREL})"
curl -fSL --retry 3 --connect-timeout 15 -o "${TMP}/${KO_NAME}" "${BASE_URL}/${KO_NAME}"
GOT_SHA="$(sha256sum "${TMP}/${KO_NAME}" | awk '{print $1}')"
if [ "$GOT_SHA" != "$KO_SHA" ]; then
  echo "[错误] ${KO_NAME} SHA-256 校验失败 (期望 ${KO_SHA}, 实际 ${GOT_SHA})" >&2
  exit 1
fi
echo "  [校验通过] ${KO_NAME} (${GOT_SHA:0:12}...)"

echo "==> 2. 校验模块 vermagic 与当前内核精确匹配"
VERMAGIC="$(modinfo -F vermagic "${TMP}/${KO_NAME}" 2>/dev/null || true)"
echo "  vermagic=${VERMAGIC}"
case "$VERMAGIC" in
  "${KREL} "*)
    ;;
  *)
    echo "[错误] vermagic (${VERMAGIC}) 与当前内核 (${KREL}) 不匹配，中止加载！" >&2
    exit 1
    ;;
esac

echo "==> 3. 检查并首次备份原版 sc8541_charger 模块（严防二次运行污染）"
mkdir -p "$BACKUP_DIR"
EXISTING_BACKUP="$(find_orig_backup || true)"
ORIG_MOD="$(find_installed_mod || true)"
if [ -n "$EXISTING_BACKUP" ]; then
  echo "  [保留首次原版备份] ${EXISTING_BACKUP}"
elif [ -n "$ORIG_MOD" ]; then
  EXT="${ORIG_MOD##*/sc8541_charger.}"
  EXISTING_BACKUP="${BACKUP_DIR}/sc8541_charger.${KREL}.orig.${EXT}"
  cp -a "$ORIG_MOD" "$EXISTING_BACKUP"
  echo "  [已创建首次原版备份] ${EXISTING_BACKUP}"
else
  echo "  [提示] ${MOD_DIR} 中未发现原版 sc8541_charger 模块文件"
fi

rollback_mod() {
  set +e
  echo "!! 新版 sc8541_charger 加载、双泵探活或持久化失败，正在自动回滚原版模块 !!" >&2
  rmmod sc8541_charger 2>/dev/null || true
  local bk=""
  bk="$(find_orig_backup || true)"
  if [ -n "$bk" ]; then
    restore_mod_from_backup "$bk" || true
  fi
  modprobe xiaomi_mca_chg 2>/dev/null || true
  modprobe sc8541_charger 2>/dev/null || true
  exit 1
}

echo "==> 4. 确认依赖、安全卸载旧模块并热加载新版提速模块"
modprobe xiaomi_mca_chg 2>/dev/null || true
if [ -d /sys/module/sc8541_charger ]; then
  modprobe -r sc8541_charger 2>/dev/null || rmmod sc8541_charger 2>/dev/null || true
  sleep 1
fi
if [ -d /sys/module/sc8541_charger ]; then
  echo "[错误] 现有 sc8541_charger 模块未能卸载，中止操作（未修改任何持久化文件）。" >&2
  exit 1
fi

if ! insmod "${TMP}/${KO_NAME}"; then
  rollback_mod
fi
sleep 1

if ! check_dual_pumps_bound; then
  echo "[错误] 主泵 (*-006a) 或副泵 (*-006c) 未绑定到 sc8541-charger！" >&2
  rollback_mod
fi

if [ "$PERSIST" -eq 1 ]; then
  if [ ! -d "$MOD_DIR" ]; then
    echo "  [警告] 模块目录 ${MOD_DIR} 不存在，本次仅内存热加载生效（重启后不保留）。" >&2
  else
    echo "==> 5. 原子持久化写入 ${MOD_DIR}（开机自动生效）"
    WANT_ZST=0
    case "${EXISTING_BACKUP:-$ORIG_MOD}" in
      *.ko.zst) WANT_ZST=1 ;;
    esac
    if [ "$WANT_ZST" -eq 1 ] && command -v zstd >/dev/null 2>&1; then
      TMP_DST="${MOD_DIR}/.sc8541_charger.new.$$.ko.zst"
      if ! zstd -q -f "${TMP}/${KO_NAME}" -o "$TMP_DST"; then
        rm -f "$TMP_DST"
        rollback_mod
      fi
      chmod 0644 "$TMP_DST"
      mv -f "$TMP_DST" "${MOD_DIR}/sc8541_charger.ko.zst"
      rm -f "${MOD_DIR}/sc8541_charger.ko" "${MOD_DIR}/sc8541_charger.ko.xz"
    else
      TMP_DST="${MOD_DIR}/.sc8541_charger.new.$$.ko"
      if ! install -m 0644 -o root -g root "${TMP}/${KO_NAME}" "$TMP_DST"; then
        rm -f "$TMP_DST"
        rollback_mod
      fi
      mv -f "$TMP_DST" "${MOD_DIR}/sc8541_charger.ko"
      rm -f "${MOD_DIR}/sc8541_charger.ko.zst" "${MOD_DIR}/sc8541_charger.ko.xz"
    fi
    if ! depmod -a "$KREL"; then
      rollback_mod
    fi
  fi
fi

echo "==> 6. 保存验收日志"
if [ -d /home/a/Downloads ]; then
  {
    echo "=== 1. 内核版本与模块绑定 ==="
    uname -a
    ls -la /sys/bus/i2c/drivers/sc8541-charger/ 2>&1 || true
    echo "=== 2. 最近 sc8541 / xiaomi_mca_chg 内核日志 ==="
    dmesg | grep -E "sc8541|SC8541|xiaomi_mca_chg|MiPPS" | tail -n 35 || true
    echo "=== 3. 当前双电芯与充电状态 ==="
    for p in /sys/class/power_supply/bq27z561-0 /sys/class/power_supply/bq27z561-1 /sys/class/power_supply/xiaomi-mca-usb; do
      if [ -d "$p" ]; then
        printf "%-18s st=%-11s cap=%-3s v=%-8s i=%-9s t=%s\n" \
          "$(basename "$p")" \
          "$(cat "$p/status" 2>/dev/null || echo -)" \
          "$(cat "$p/capacity" 2>/dev/null || echo -)" \
          "$(cat "$p/voltage_now" 2>/dev/null || echo -)" \
          "$(cat "$p/current_now" 2>/dev/null || echo -)" \
          "$(cat "$p/temp" 2>/dev/null || echo -)"
      fi
    done
  } > "$REPORT"
  if id -u a >/dev/null 2>&1; then
    chown a:a "$REPORT" 2>/dev/null || true
  fi
  echo "  [已保存验收日志] $REPORT"
fi

echo ""
echo "[OK] 新版 SC8541 原厂级提速电荷泵模块已热加载运行！"
echo "  注：如需一键回滚原版模块，执行: sudo bash $0 --rollback"
