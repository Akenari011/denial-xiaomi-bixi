#!/usr/bin/env bash
# Xiaomi MIX Flip 2 (bixi) 主摄 39-40 条蓝紫竖线 5 秒精准定位诊断脚本 (只读，不修改系统)
set -u

echo "=== 1. 当前运行中的 braun / ov50e40 版本与 dmesg ==="
sha256sum /usr/bin/braun /usr/share/braun/sensors/ov50e40.toml 2>/dev/null || true
cat /usr/share/braun/sensors/ov50e40.toml 2>/dev/null || true
dmesg | grep -iE "ov50e40|camss|csid|csiphy|vfe|gt9764" | tail -n 20 || true

echo "=== 2. braun.service 近期日志 (GPU/CPU模式, 曝光/增益/错误) ==="
journalctl -u braun.service -b --no-pager -n 35 || true

echo "=== 3. braunctl list (ov50e40 完整参数) ==="
braunctl list 2>&1 | grep -A 10 "^ov50e40" || true

echo "=== 4. 抓 1 帧预览 PPM + 1 帧拍照 JPG 并现场测量精确竖线列坐标/RGB/周期 ==="
TMP="$(mktemp -d /tmp/bixi-cam-diag.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT

timeout 20 braunctl preview ov50e40 "$TMP/prev.ppm" 2>&1 || true
timeout 25 braunctl shot ov50e40 "$TMP/shot.jpg" 2>&1 || true

python3 - "$TMP/prev.ppm" "$TMP/shot.jpg" <<'PY'
import sys, os, math

ppm_path, jpg_path = sys.argv[1], sys.argv[2]
if os.path.isfile(ppm_path):
    data = open(ppm_path, "rb").read()
    # Parse P6 PPM
    i = 0
    tokens = []
    while len(tokens) < 4:
        while data[i:i+1] in (b' ', b'\n', b'\r', b'\t'): i += 1
        if data[i:i+1] == b'#':
            while data[i:i+1] != b'\n': i += 1
            continue
        j = i
        while data[j:j+1] not in (b' ', b'\n', b'\r', b'\t'): j += 1
        tokens.append(data[i:j].decode())
        i = j
    i += 1
    w, h = int(tokens[1]), int(tokens[2])
    rgb = data[i:]
    print(f"PREVIEW PPM: {w}x{h} (bytes={len(rgb)})")

    # Compute column-averaged R, G, B across middle half of image
    y0, y1 = h // 4, 3 * h // 4
    col_r, col_g, col_b = [0.0]*w, [0.0]*w, [0.0]*w
    rows = 0
    for y in range(y0, y1, 2):
        off = y * w * 3
        for x in range(w):
            p = off + x * 3
            col_r[x] += rgb[p]
            col_g[x] += rgb[p+1]
            col_b[x] += rgb[p+2]
        rows += 1
    col_r = [v/rows for v in col_r]
    col_g = [v/rows for v in col_g]
    col_b = [v/rows for v in col_b]
    bmg = [col_b[x] - col_g[x] for x in range(w)]
    med = sorted(bmg)[w//2]
    mx = max(bmg)
    print(f"  col mean R={sum(col_r)/w:.1f} G={sum(col_g)/w:.1f} B={sum(col_b)/w:.1f} | (B-G) med={med:.1f} max={mx:.1f}")
    # Find all columns where (B-G) > med + 12
    hot = [x for x in range(w) if bmg[x] > med + 12]
    # Group contiguous hot columns into stripe centers
    stripes = []
    for x in hot:
        if not stripes or x > stripes[-1][1] + 2:
            stripes.append([x, x])
        else:
            stripes[-1][1] = x
    print(f"  stripes count={len(stripes)} (threshold B-G>{med+12:.1f})")
    if stripes:
        centers = [(a+b)/2 for a,b in stripes]
        diffs = [round(centers[k+1]-centers[k], 2) for k in range(len(centers)-1)]
        widths = [b-a+1 for a,b in stripes]
        print(f"  first 15 stripes (x0..x1): {stripes[:15]}")
        print(f"  spacings[:20]: {diffs[:20]}")
        print(f"  widths[:20]: {widths[:20]}")
        # Print exact pixel profile around stripe 3
        s_idx = min(3, len(stripes)-1)
        cx = int(centers[s_idx])
        print(f"  profile around x={cx}:")
        for x in range(max(0, cx-4), min(w, cx+5)):
            print(f"    x={x:4d}: R={col_r[x]:5.1f} G={col_g[x]:5.1f} B={col_b[x]:5.1f} (B-G={bmg[x]:+5.1f})")

    # Also check ROW-averaged profile (horizontal stripes?)
    row_bmg = []
    for y in range(h):
        off = y * w * 3
        s = 0.0
        for x in range(w//4, 3*w//4, 4):
            p = off + x * 3
            s += rgb[p+2] - rgb[p+1]
        row_bmg.append(s / ((w//2)//4))
    rmed = sorted(row_bmg)[h//2]
    print(f"  ROW (B-G) med={rmed:.1f} min={min(row_bmg):.1f} max={max(row_bmg):.1f}")
else:
    print("PREVIEW PPM missing")

if os.path.isfile(jpg_path):
    print(f"SHOT JPG: size={os.path.getsize(jpg_path)} bytes")
PY

echo "=== 5. 额外检查：测试单帧曝光后的 braun 日志与 V4L2 当前寄存器控件值 ==="
journalctl -u braun.service -b --no-pager -n 15 || true
if command -v v4l2-ctl >/dev/null 2>&1; then
  for sd in /dev/v4l-subdev*; do
    name="$(cat /sys/class/video4linux/$(basename "$sd")/name 2>/dev/null || true)"
    if echo "$name" | grep -q "ov50e40"; then
      echo "--- v4l2-ctl $sd ($name) ---"
      v4l2-ctl -d "$sd" --list-ctrls 2>&1 || true
    fi
  done
fi
