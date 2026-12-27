#!/usr/bin/env bash
set -euo pipefail

echo "==> 1. 写入 /etc/braun 角色分工与超广角柔和防撞击对焦行程 (零重启热生效)"
mkdir -p /etc/braun

cat > /etc/braun/ov50e40.toml <<'EOF'
# Xiaomi MIX Flip 2 rear main camera (OVX8000 / OV50E40, 23 mm equivalent)
role = "main"
EOF

cat > /etc/braun/s5kjn5.toml <<'EOF'
# Xiaomi MIX Flip 2 rear ultrawide camera (S5KJN5, 14 mm equivalent, GT9764V AF)
role = "ultrawide"
zoom = 0.6

# Keep away from the 0 / 1023 mechanical end-stops to prevent loud clicking.
[focus]
travel = [160, 720]
start = 280
EOF

echo "==> 2. 适度收紧小底传感器暗光最大模拟增益 (降低暗光噪点)"
if [ -d /usr/share/braun/sensors ]; then
  cat > /usr/share/braun/sensors/ov32b40.toml <<'EOF'
# OmniVision OV32B40. Gain is code / 256 from 0x0100 to 0x0f80 (15.5x).
black = 64
white = 1000
analogue_gain = { m0 = 1, c0 = 0, m1 = 0, c1 = 256 }
max_gain = 8
EOF
  cat > /usr/share/braun/sensors/s5kjn5.toml <<'EOF'
# Samsung S5KJN5. Gain is code / 32 from 0x0020 (1x).
black = 64
analogue_gain = { m0 = 1, c0 = 0, m1 = 0, c1 = 32 }
max_gain = 8
EOF
fi

systemctl restart braun.service
sleep 1
echo "==> 3. 验证 braun 识别结果 (现在默认主摄为 1x 大底 ov50e40，超广角为 0.6x)"
braunctl list 2>&1 || true

echo "==> 4. 提取原厂超广角 GT9764V 与主摄马达精确 SAC 阻尼寄存器与地址"
python3 - <<'PY'
import os, re, struct

base = "/run/stock-firmware/odm/lib64/camera"
for fn in [
    "com.qti.sensormodule.bixi_ofilm_s5kjn5_ultra_i.bin",
    "com.qti.sensormodule.bixi_sunny_ovx8000_wide_i.bin",
]:
    p = os.path.join(base, fn)
    d = open(p, "rb").read()
    print(f"\n=== {fn} actuatorDriver ===")
    # 找出含 actuator 名字的字符串之后的数据区
    for kw in [b"gt9764v_ultra_i_actuator", b"gt9764ber_wide_i_actuator", b"ak7316_wide_i_actuator"]:
        pos = 0
        while True:
            i = d.find(kw, pos)
            if i < 0: break
            if i > 0x400:
                blk = d[max(0, i-32):i+320]
                print(f"  hit {kw.decode()} @{hex(i)}:")
                print("    hex:", blk.hex())
            pos = i + len(kw)
    # 同时查原厂 tuned.bin 的大小与前 256B 段名（供后续提取 AWB/CCM）
    tfn = fn.replace("sensormodule", "tuned")
    tp = os.path.join(base, tfn)
    if os.path.isfile(tp):
        td = open(tp, "rb").read()
        names = [m.decode("ascii") for m in re.findall(rb"[A-Za-z][A-Za-z0-9_]{3,30}", td[:4096])]
        print(f"  tuned {tfn} ({len(td)}B) head_tags:", names[:25])
PY
