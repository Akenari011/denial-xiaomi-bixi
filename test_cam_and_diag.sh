#!/usr/bin/env bash
set -euo pipefail

echo "=== 1. 实拍前置 OV32B40 与 后置超广角 S5KJN5 首图 ==="
mkdir -p /home/a/Pictures
for cam in ov32b40 s5kjn5; do
  out="/home/a/Pictures/bixi_${cam}_test.jpg"
  rm -f "$out"
  echo "--- 试拍 $cam -> $out ---"
  if timeout -k 2 25 braunctl shot "$cam" "$out" 2>&1; then
    chown a:a "$out" 2>/dev/null || true
    ls -lh "$out"
    file "$out" 2>/dev/null || true
  else
    echo "  [拍摄失败 exit=$?]"
  fi
done

echo "=== 2. 拍摄后内核 CAMSS / CSIPHY / 传感器日志 ==="
dmesg | grep -iE 'camss|csiphy|ov32b40|s5kjn5|ov50e40|gt9764|pm8010|cci|camera_wide|vfe|csid|frame|timeout|overflow' | tail -n 50 || true

echo "=== 3. 原厂 ODM 相机模块清单与主摄 OVX8000 / 超广角精确参数提取 ==="
ls /run/stock-firmware/odm/lib64/camera/ 2>/dev/null | grep -iE 'bixi|ovx8000|ov50e|s5kjn5|ov32b40|actuator|ois' || true
python3 - <<'PY'
import glob, os, struct

base = "/run/stock-firmware/odm/lib64/camera"
for pat in ["com.qti.sensormodule.bixi_*.bin", "com.qti.sensor.bixi_*ovx8000*.so", "com.qti.sensor.bixi_*s5kjn5*.so"]:
    for p in sorted(glob.glob(os.path.join(base, pat))):
        d = open(p, "rb").read()
        name = os.path.basename(p)
        print(f"FILE: {name} ({len(d)}B)")
        if name.endswith(".bin"):
            # 高通 sensormodule.bin 是 protobuf/二进制结构，提取可见字符串与附近十六进制
            import re
            strs = [m.decode("ascii") for m in re.findall(rb"[A-Za-z0-9_./-]{4,}", d)]
            print("  strs:", strs[:30])
            # 搜索 slave_info (常见 0x20/0x36/0x6c/0x7a/0x5a/0x18/0x10 附近小端 u32)
            for label, val in [("0x20", 0x20), ("0x6c", 0x6c), ("0x7a", 0x7a), ("0x300a", 0x300a), ("0x300b", 0x300b), ("0x5045", 0x5045), ("0x5650", 0x5650), ("0x38e5", 0x38e5), ("0x3242", 0x3242)]:
                b2 = struct.pack("<H", val)
                idx = d.find(b2)
                if idx >= 0:
                    print(f"  hit {label}@{hex(idx)}: {d[max(0,idx-12):idx+20].hex()}")
        else:
            # 在 .so 里搜索 SensorSlaveInfo (i2c 8-bit slaveAddress 后面通常紧跟 sensorIdRegAddr 和 sensorId)
            for tag, reg_b in [("reg300a", b"\x0a\x30\x00\x00"), ("reg300b", b"\x0b\x30\x00\x00"), ("reg0000", b"\x00\x00\x00\x00\xe5\x38")]:
                pos = 0
                hits = []
                while len(hits) < 3:
                    i = d.find(reg_b, pos)
                    if i < 0: break
                    hits.append((hex(i), d[max(0,i-16):i+24].hex()))
                    pos = i + 4
                if hits:
                    print(f"  {tag}:", hits)
PY

echo "=== 4. 排查刚才首次重启卡住日志 (journalctl -b -1 末尾 20 行) ==="
journalctl -b -1 -n 20 --no-pager 2>/dev/null || true
