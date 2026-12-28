#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) 跨槽免电脑一步修复 boot_a -> v4.5a (适配 Slot B 原厂 Android su 与 Slot A Linux)
# - 绝对红线：仅读写 boot_a，绝不触碰任何 _b 分区！
# - 使用静态 patch-boot-gki --keep-tail，原地保留 boot_a 中的 v4.5 tail.erofs 与 cmdline，仅替换内核为 Image-v45a。
# - 全程 SHA-256 校验 + 写后 96 MiB 回读校验 + 失败自动回滚。
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请先获取 root 权限 (su / sudo) 后再运行。" >&2
  exit 1
fi

BOOT_A=""
for cand in /dev/block/by-name/boot_a /dev/disk/by-partlabel/boot_a; do
  if [ -e "$cand" ]; then
    BOOT_A="$cand"
    break
  fi
done
if [ -z "$BOOT_A" ]; then
  echo "错误: 未找到 boot_a 分区设备" >&2
  exit 1
fi

REAL_BOOT_A="$(readlink -f "$BOOT_A" 2>/dev/null || echo "$BOOT_A")"
REAL_BOOT_B="$(readlink -f /dev/block/by-name/boot_b 2>/dev/null || readlink -f /dev/disk/by-partlabel/boot_b 2>/dev/null || true)"
if [ -n "$REAL_BOOT_B" ] && [ "$REAL_BOOT_A" = "$REAL_BOOT_B" ]; then
  echo "安全中止: boot_a 与 boot_b 指向同一设备!" >&2
  exit 1
fi

echo "==> 目标只写: $BOOT_A ($REAL_BOOT_A) [绝不触碰 Slot B]"

IMG_GZ_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/bixi-cam-lp-v4/Image-v45a.gz"
IMG_GZ_SHA="3328b6fab31793da5e12f95ef9160bf1d4bc44610aa2839049df851eab9f70af"
IMG_RAW_SHA="8ad8194e6191bf1f5bdc9006c7250f6a46b55a7235746c0a468caf4382eeb0b9"
PATCH_URL="https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-k102-boot-2/patch-boot-gki"
PATCH_SHA="028e22da7d7d3376949554cdab8e05e7183032cd457209a1a26761e8880c4297"

if [ -d /data/local/tmp ]; then
  WORK="/data/local/tmp/bixi_rescue_v45a_$$"
else
  WORK="/tmp/bixi_rescue_v45a_$$"
fi
mkdir -p "$WORK"
trap 'rm -rf "$WORK"' EXIT

sha_of() {
  sha256sum "$1" | cut -d' ' -f1
}

dl_verify() {
  local name="$1"
  local url="$2"
  local want="$3"
  local dst="$WORK/$name"
  echo "  [下载] $name ..."
  curl -fSL --retry 3 --connect-timeout 15 -o "$dst" "$url"
  local got
  got="$(sha_of "$dst")"
  if [ "$got" != "$want" ]; then
    echo "错误: $name SHA-256 校验失败 (期望 $want, 实际 $got)" >&2
    exit 1
  fi
  echo "  [校验通过] $name (${got:0:12}...)"
}

echo "==> 1. 下载并校验静态 patch-boot-gki 与修复版 Image-v45a.gz"
dl_verify "patch-boot-gki" "$PATCH_URL" "$PATCH_SHA"
chmod 0755 "$WORK/patch-boot-gki"
dl_verify "Image-v45a.gz" "$IMG_GZ_URL" "$IMG_GZ_SHA"

echo "==> 2. 解压并校验 Image-v45a 原始字节"
gzip -dc "$WORK/Image-v45a.gz" > "$WORK/Image-v45a"
GOT_RAW="$(sha_of "$WORK/Image-v45a")"
if [ "$GOT_RAW" != "$IMG_RAW_SHA" ]; then
  echo "错误: 解压后 Image-v45a SHA-256 异常 ($GOT_RAW)" >&2
  exit 1
fi
echo "  [OK] Image-v45a 就绪 (${GOT_RAW:0:12}...)"

echo "==> 3. 读取当前 96 MiB boot_a 镜像并留存本地备份"
dd if="$BOOT_A" of="$WORK/boot_a_cur.img" bs=1048576 count=96 2>/dev/null
CUR_SZ="$(wc -c < "$WORK/boot_a_cur.img" | tr -d '[:space:]')"
if [ "$CUR_SZ" -ne 100663296 ]; then
  echo "错误: boot_a 备份大小异常 ($CUR_SZ != 100663296)" >&2
  exit 1
fi
CUR_SHA="$(sha_of "$WORK/boot_a_cur.img")"
echo "  [读取完成] 原 boot_a SHA-256 = ${CUR_SHA:0:16}..."

echo "==> 4. 原地保留 v4.5 tail.erofs 与 cmdline (--keep-tail)，替换为 v4.5a 修复内核"
"$WORK/patch-boot-gki" "$WORK/boot_a_cur.img" "$WORK/Image-v45a" "$WORK/boot_a_v45a.img" --keep-tail
NEW_SZ="$(wc -c < "$WORK/boot_a_v45a.img" | tr -d '[:space:]')"
if [ "$NEW_SZ" -ne 100663296 ]; then
  echo "错误: 新 boot_a 大小异常 ($NEW_SZ != 100663296)" >&2
  exit 1
fi
NEW_SHA="$(sha_of "$WORK/boot_a_v45a.img")"
echo "  [合成通过] 新 boot_a SHA-256 = ${NEW_SHA:0:16}..."

echo "==> 5. 写入 $BOOT_A 并执行 96 MiB 完整回读校验 (绝不触碰 Slot B)"
dd if="$WORK/boot_a_v45a.img" of="$BOOT_A" bs=1048576 count=96 2>/dev/null
sync
RB_SHA="$(dd if="$BOOT_A" bs=1048576 count=96 2>/dev/null | sha256sum | cut -d' ' -f1)"
if [ "$RB_SHA" != "$NEW_SHA" ]; then
  echo "!! 回读校验失败 ($RB_SHA != $NEW_SHA)，立刻自动回滚原 boot_a !!" >&2
  dd if="$WORK/boot_a_cur.img" of="$BOOT_A" bs=1048576 count=96 2>/dev/null
  sync
  exit 1
fi

echo ""
echo "=== 救机并升级成功！boot_a 已原地修复为 v4.5a (96 MiB 回读 100% 一致) ==="
echo "已保留全部 v4.5 tail.erofs / 固件 / cmdline，Slot B 未动任何一字节。"
echo "现在切回 Slot A 重启即可正常进入 v4.5a Denial Linux！"
