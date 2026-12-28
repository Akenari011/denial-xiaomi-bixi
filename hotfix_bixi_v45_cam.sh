#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) v4.5 免重启主摄 DCG/BLC 修复 + 马达静音热更 + 竖线根因实测脚本
# 1) 热替换 ov50e40_v45.ko: 按原厂 OVX8000 .so 动态切换 0x3506 (DCG <4x=0xf9, >=4x=0xfb) + 恢复 0x4012=0x8c
# 2) 热替换 gt9764_v45.ko: 收紧开相机/对焦步幅 64->16、延时 4.5ms + 唤醒先归零 DAC，消除“响一下”
# 3) 自动在真机做 4 组免重启实拍对比（含两帧相位漂移检测 + LCG/HCG 对比 + 电源轨实时状态）
set -euo pipefail

if [ "$(id -u)" -ne 0 ]; then
  echo "请使用 sudo 运行此脚本。" >&2
  exit 1
fi

BASE_URL="https://github.com/Akenari011/denial-xiaomi-bixi/raw/power-opt-v2"
OV50_SHA="e493d275e7da08ea2411161c02a9cc35e131c27ceb56930d007520188a635966"
GT_SHA="6b888f1a2253d7318b11e6bdc54f85b2c6a6a0ebe0a5f8a414e70cd17943d364"

TMP="$(mktemp -d /tmp/bixi-v45-cam.XXXXXX)"
cleanup() {
  if [ -d /sys/module/ov50e40/parameters ]; then
    echo -1 > /sys/module/ov50e40/parameters/dcg_mode 2>/dev/null || true
    echo 140 > /sys/module/ov50e40/parameters/reg4012 2>/dev/null || true
    echo N > /sys/module/ov50e40/parameters/redmagic_compat 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

dl_verify() {
  local name="$1"
  local url="$2"
  local want="$3"
  local dst="$TMP/$name"
  echo "  [下载] $name ..."
  curl -fSL --retry 3 --connect-timeout 15 -o "$dst" "$url"
  local got
  got="$(sha256sum "$dst" | awk '{print $1}')"
  if [ "$got" != "$want" ]; then
    echo "错误: $name SHA-256 校验失败 (期望 $want, 实际 $got)" >&2
    exit 1
  fi
  echo "  [校验通过] $name (${got:0:12}...)"
}

hot_swap_i2c_mod() {
  local mod="$1"
  local ko_path="$2"
  local drv_dir="/sys/bus/i2c/drivers/$mod"
  local unbound=()
  if [ -d "$drv_dir" ]; then
    for dev in "$drv_dir"/[0-9]*-[0-9a-f]*; do
      [ -e "$dev" ] || continue
      local bname
      bname="$(basename "$dev")"
      echo "  [解绑 $mod] $bname"
      echo "$bname" > "$drv_dir/unbind"
      unbound+=("$bname")
    done
    sleep 0.3
  fi

  if grep -q "^${mod} " /proc/modules; then
    if ! rmmod "$mod" 2>/dev/null; then
      echo "  [警告] $mod 仍被占用，恢复绑定..." >&2
      for bname in "${unbound[@]}"; do
        echo "$bname" > "$drv_dir/bind" 2>/dev/null || true
      done
      return 1
    fi
  fi

  if insmod "$ko_path"; then
    udevadm settle --timeout=3 2>/dev/null || true
    sleep 0.4
    echo "  [OK] $mod 热加载成功！"
    return 0
  else
    echo "  [警告] insmod $ko_path 失败，尝试回滚..." >&2
    modprobe "$mod" 2>/dev/null || true
    return 1
  fi
}

echo "==> 1. 下载并校验 ov50e40_v45.ko 与 gt9764_v45.ko"
dl_verify "ov50e40_v45.ko" "${BASE_URL}/ov50e40_v45.ko" "$OV50_SHA"
dl_verify "gt9764_v45.ko" "${BASE_URL}/gt9764_v45.ko" "$GT_SHA"

echo "==> 2. 临时停止 braun.service 并热替换主摄与马达模块 (免重启)"
systemctl stop braun.service 2>/dev/null || true
sleep 0.2

KREL="$(uname -r)"
if [ "$KREL" != "7.4.0+" ]; then
  echo "错误: 当前内核为 $KREL (期望 7.4.0+)" >&2
  systemctl start braun.service 2>/dev/null || true
  exit 1
fi

hot_swap_i2c_mod "ov50e40" "$TMP/ov50e40_v45.ko"
hot_swap_i2c_mod "gt9764" "$TMP/gt9764_v45.ko" || true

systemctl start braun.service 2>/dev/null || true
sleep 1
dmesg | grep -E "ov50e40|gt9764" | tail -n 8 || true

echo "==> 3. 检查主摄相关电源轨实时模式 (vreg_bob2 / avdd / dvdd / vaf)"
for r in /sys/class/regulator/regulator.*; do
  [ -r "$r/name" ] || continue
  rn="$(cat "$r/name" 2>/dev/null || true)"
  case "$rn" in
    *bob2*|*wide_avdd*|*l1i*|*l7m*|*l10b*)
      st="$(cat "$r/state" 2>/dev/null || echo ?)"
      uv="$(cat "$r/microvolts" 2>/dev/null || echo ?)"
      md="$(cat "$r/mode" 2>/dev/null || echo -)"
      echo "  $rn: state=$st uV=$uv mode=$md"
      ;;
  esac
done

echo "==> 4. 实测 A/B/C 三组预览并检查跨帧相位漂移 (约 12 秒，请勿遮挡后摄)"
echo -1 > /sys/module/ov50e40/parameters/dcg_mode
echo 140 > /sys/module/ov50e40/parameters/reg4012
echo N > /sys/module/ov50e40/parameters/redmagic_compat
timeout 20 braunctl preview ov50e40 "$TMP/a1.ppm" 2>&1 | tail -n 2 || true
sleep 0.4
timeout 20 braunctl preview ov50e40 "$TMP/a2.ppm" 2>&1 | tail -n 2 || true

for sd in /dev/v4l-subdev*; do
  sname="$(cat "/sys/class/video4linux/$(basename "$sd")/name" 2>/dev/null || true)"
  if echo "$sname" | grep -q "ov50e40"; then
    echo "--- Group A (DCG auto + 0x4012=0x8c) 实时控制值 ---"
    v4l2-ctl -d "$sd" --get-ctrl=exposure,analogue_gain,vertical_blanking 2>&1 || true
  fi
done

echo 0 > /sys/module/ov50e40/parameters/dcg_mode
echo 132 > /sys/module/ov50e40/parameters/reg4012
timeout 20 braunctl preview ov50e40 "$TMP/b_old.ppm" 2>&1 | tail -n 2 || true

echo -1 > /sys/module/ov50e40/parameters/dcg_mode
echo 140 > /sys/module/ov50e40/parameters/reg4012
echo Y > /sys/module/ov50e40/parameters/redmagic_compat
timeout 20 braunctl preview ov50e40 "$TMP/c_rm.ppm" 2>&1 | tail -n 2 || true

echo -1 > /sys/module/ov50e40/parameters/dcg_mode
echo 140 > /sys/module/ov50e40/parameters/reg4012
echo N > /sys/module/ov50e40/parameters/redmagic_compat

echo "==> 5. 精确像素级定量结果与跨帧位移分析"
python3 - "$TMP/a1.ppm" "$TMP/a2.ppm" "$TMP/b_old.ppm" "$TMP/c_rm.ppm" <<'PY'
import sys, os, math

def load_ppm(path):
    data = open(path, "rb").read()
    i = 0; toks = []
    while len(toks) < 4:
        while data[i:i+1] in (b' ', b'\n', b'\r', b'\t'): i += 1
        if data[i:i+1] == b'#':
            while data[i:i+1] != b'\n': i += 1
            continue
        j = i
        while data[j:j+1] not in (b' ', b'\n', b'\r', b'\t'): j += 1
        toks.append(data[i:j].decode()); i = j
    return int(toks[1]), int(toks[2]), data[i+1:]

def analyze(label, path):
    if not os.path.isfile(path):
        print(f"=== {label}: MISSING ===")
        return None
    w, h, rgb = load_ppm(path)
    y0, y1 = h // 4, 3 * h // 4
    cr, cg, cb = [0.0]*w, [0.0]*w, [0.0]*w
    rows = 0
    for y in range(y0, y1, max(1, (y1-y0)//160)):
        off = y * w * 3
        for x in range(w):
            p = off + x * 3
            cr[x] += rgb[p]; cg[x] += rgb[p+1]; cb[x] += rgb[p+2]
        rows += 1
    cr = [v/rows for v in cr]; cg = [v/rows for v in cg]; cb = [v/rows for v in cb]
    bmg = [cb[x] - cg[x] for x in range(w)]
    # High-pass B-G (subtract local 15-px mean) so scene color gradients don't hide or fake stripes
    rad = 7
    hp = [bmg[x] - sum(bmg[max(0,x-rad):min(w,x+rad+1)])/(min(w,x+rad+1)-max(0,x-rad)) for x in range(w)]
    med = sorted(bmg)[w//2]
    hot = [x for x in range(w) if hp[x] > 4.0]
    stripes = []
    for x in hot:
        if not stripes or x > stripes[-1][1] + 2:
            stripes.append([x, x])
        else:
            stripes[-1][1] = x
    centers = [round((a+b)/2, 1) for a,b in stripes]
    hp_std = math.sqrt(sum(v*v for v in hp) / w)
    # DFT of high-pass B-G
    best = (0.0, 0, 0.0)
    for k in range(15, 100):
        re = sum(hp[m]*math.cos(2*math.pi*k*m/w) for m in range(w))
        im = sum(hp[m]*math.sin(2*math.pi*k*m/w) for m in range(w))
        mag = math.hypot(re, im) * 2 / w
        if mag > best[0]:
            best = (mag, k, w / k)
    print(f"=== {label} ({w}x{h}) ===")
    print(f"  mean RGB=({sum(cr)/w:.1f},{sum(cg)/w:.1f},{sum(cb)/w:.1f}) hp_BG_std={hp_std:.2f} max_hp_BG={max(hp):+.1f} min_hp_BG={min(hp):+.1f}")
    print(f"  stripes(hp_BG>4): count={len(stripes)} first12_centers={centers[:12]}")
    print(f"  DFT(hp_BG): mag={best[0]:.2f} cycles={best[1]} period={best[2]:.2f}px")
    return hp, centers

r_a1 = analyze("A1: v4.5 DCG-auto + 0x4012=0x8c (frame 1)", sys.argv[1])
r_a2 = analyze("A2: v4.5 DCG-auto + 0x4012=0x8c (frame 2)", sys.argv[2])
r_b  = analyze("B : old LCG-0xf9 + 0x4012=0x84 (v4.4 ctrl)", sys.argv[3])
r_c  = analyze("C : v4.5 DCG-auto + RedMagic-compat", sys.argv[4])

if r_a1 and r_a2:
    hp1, c1 = r_a1
    hp2, c2 = r_a2
    w = len(hp1)
    # Cross-correlation lag in [-15..+15]
    best_lag, best_cc = 0, -1e18
    for lag in range(-15, 16):
        s = sum(hp1[x] * hp2[x + lag] for x in range(max(0, -lag), min(w, w - lag)))
        if s > best_cc:
            best_cc, best_lag = s, lag
    norm = math.sqrt(sum(v*v for v in hp1) * sum(v*v for v in hp2)) + 1e-9
    cc0 = sum(hp1[x]*hp2[x] for x in range(w)) / norm
    print(f"\n=== 跨帧相位检测 (A1 vs A2) ===")
    print(f"  zero-lag corr={cc0:.3f} | best_lag={best_lag} px (peak_corr={best_cc/norm:.3f})")
    print(f"  A1 centers[:10]={c1[:10]}")
    print(f"  A2 centers[:10]={c2[:10]}")
PY

echo ""
echo "=== v4.5 热更新测试完成（无需重启）！现在请打开相机感受：1) 开相机马达是否静音；2) 1x 预览竖线与画质变化！ ==="
