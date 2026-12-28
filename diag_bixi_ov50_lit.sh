#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) 有光场景 预览 vs 成片 vs 超广角 同场对照诊断脚本 (100% 只读)
# 运行时请抬起手机让后置摄像头对准室内有光区域（不要遮住背面镜头）！
set -u

TMP="$(mktemp -d /tmp/bixi-cam-lit.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

echo "==> 1. 抓拍主摄 ov50e40 有光预览 PPM 与成片 JPG (请确保后摄未遮挡)..."
timeout 20 braunctl preview ov50e40 "$TMP/ov50_prev.ppm" 2>&1 || true
echo "--- 预览后主摄实时 exposure / analogue_gain ---"
for sd in /dev/v4l-subdev*; do
  name="$(cat /sys/class/video4linux/$(basename "$sd")/name 2>/dev/null || true)"
  if echo "$name" | grep -q "ov50e40"; then
    v4l2-ctl -d "$sd" --get-ctrl=exposure,analogue_gain,vertical_blanking 2>&1 || true
  fi
done

timeout 25 braunctl shot ov50e40 "$TMP/ov50_shot.jpg" 2>&1 || true

echo "==> 2. 对照组：抓拍超广角 s5kjn5 同场景预览 PPM..."
timeout 20 braunctl preview s5kjn5 "$TMP/jn5_prev.ppm" 2>&1 || true

echo "==> 3. 精确像素级对比分析 (主摄预览 vs 主摄成片 vs 超广角预览)"
python3 - "$TMP/ov50_prev.ppm" "$TMP/ov50_shot.jpg" "$TMP/jn5_prev.ppm" <<'PY'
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

def analyze_rgb(label, w, h, rgb):
    y0, y1 = h // 4, 3 * h // 4
    cr, cg, cb = [0.0]*w, [0.0]*w, [0.0]*w
    rows = 0
    for y in range(y0, y1, max(1, (y1-y0)//200)):
        off = y * w * 3
        for x in range(w):
            p = off + x * 3
            cr[x] += rgb[p]; cg[x] += rgb[p+1]; cb[x] += rgb[p+2]
        rows += 1
    cr = [v/rows for v in cr]; cg = [v/rows for v in cg]; cb = [v/rows for v in cb]
    bmg = [cb[x] - cg[x] for x in range(w)]
    med = sorted(bmg)[w//2]
    # Find spikes above med + 8
    hot = [x for x in range(w) if bmg[x] > med + 8]
    stripes = []
    for x in hot:
        if not stripes or x > stripes[-1][1] + 2:
            stripes.append([x, x])
        else:
            stripes[-1][1] = x
    print(f"=== {label}: {w}x{h} ===")
    print(f"  mean R={sum(cr)/w:.1f} G={sum(cg)/w:.1f} B={sum(cb)/w:.1f} | (B-G) med={med:.1f} min={min(bmg):.1f} max={max(bmg):.1f}")
    print(f"  stripes(B-G>med+8): count={len(stripes)}")
    if stripes:
        centers = [(a+b)/2 for a,b in stripes]
        diffs = [round(centers[k+1]-centers[k], 2) for k in range(len(centers)-1)]
        widths = [b-a+1 for a,b in stripes]
        print(f"  first 15 stripes: {stripes[:15]}")
        print(f"  spacings[:20]: {diffs[:20]}")
        print(f"  widths[:20]: {widths[:20]}")
        cx = int(centers[min(3, len(centers)-1)])
        print(f"  exact pixel profile around x={cx} (out of w={w}):")
        for x in range(max(0, cx-4), min(w, cx+5)):
            print(f"    x={x:4d}: R={cr[x]:5.1f} G={cg[x]:5.1f} B={cb[x]:5.1f} (B-G={bmg[x]:+5.1f}, R-G={cr[x]-cg[x]:+5.1f})")
    # Also check high-frequency DFT peak in (B-G)
    sig = [v - med for v in bmg]
    best = (0.0, 0, 0.0)
    # downsample to <= 768 for fast DFT
    step = max(1, w // 768)
    s2 = sig[::step]
    n2 = len(s2)
    for k in range(15, min(120, n2//3)):
        re = sum(s2[m]*math.cos(2*math.pi*k*m/n2) for m in range(n2))
        imv = sum(s2[m]*math.sin(2*math.pi*k*m/n2) for m in range(n2))
        mag = math.hypot(re, imv) / n2
        if mag > best[0]:
            best = (mag, k, w / k)
    print(f"  DFT peak(B-G): mag={best[0]:.2f} cycles={best[1]} period={best[2]:.2f}px")

    # Check row variation too
    rmean = []
    for y in range(0, h, max(1, h//256)):
        off = y * w * 3
        s = 0.0; cnt = 0
        for x in range(w//4, 3*w//4, max(1, (w//2)//128)):
            p = off + x * 3
            s += rgb[p+2] - rgb[p+1]; cnt += 1
        rmean.append(s / cnt)
    rm = sorted(rmean)[len(rmean)//2]
    print(f"  ROW (B-G): med={rm:.1f} min={min(rmean):.1f} max={max(rmean):.1f}")

p1, p2, p3 = sys.argv[1:4]
if os.path.isfile(p1):
    w, h, rgb = load_ppm(p1)
    analyze_rgb("OV50E40 PREVIEW PPM", w, h, rgb)
if os.path.isfile(p2):
    try:
        from PIL import Image
        im = Image.open(p2).convert("RGB")
        # Resize to 768x1024 with box filter or direct inspect
        w, h = im.size
        analyze_rgb("OV50E40 SHOT JPG", w, h, im.tobytes())
    except Exception as e:
        print(f"OV50E40 SHOT JPG: size={os.path.getsize(p2)} (PIL err: {e})")
if os.path.isfile(p3):
    w, h, rgb = load_ppm(p3)
    analyze_rgb("S5KJN5 PREVIEW PPM", w, h, rgb)
PY
