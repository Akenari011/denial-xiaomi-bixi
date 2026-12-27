#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
import os, struct

base = "/run/stock-firmware/odm/lib64/camera"

def scan_driver_data(fn):
    d = open(os.path.join(base, fn), "rb").read()
    # Header: 0xdc 之前 12B 是 cameraModuleData 的 (data_off, data_size)
    p = d.find(b"cameraModuleData")
    data_off, data_sz = struct.unpack_from("<II", d, p - 12)
    blob = d[data_off : data_off + data_sz]
    print(f"\n=== {fn}: data_off={hex(data_off)} data_sz={data_sz} ===")

    # 在 blob 里找 "bixi_" 模块短名之后的第 1 个 sensorDriverData (通常在紧接着 cameraModuleData 几百字节后，或找常见寄存器 0x300b/0x300a/0x0000 或 MCLK 19200000/24000000)
    for freq_name, freq in [("19.2MHz", 19200000), ("24MHz", 24000000)]:
        needle = struct.pack("<I", freq)
        pos = 0
        hits = []
        while len(hits) < 6:
            i = blob.find(needle, pos)
            if i < 0: break
            hits.append(hex(data_off + i))
            pos = i + 4
        if hits:
            print(f"  MCLK {freq_name} hits: {hits}")

    # 找 slaveInfo: 在 blob 里搜索 <u32 slave_addr> 后 0..24B 内出现 regAddrType(2) / regDataType(1 or 2) / sensorIdRegAddr (0x300a/0x300b/0x0000)
    # 先对已知值做精确搜索
    for tag, vals in [
        ("ov32b40(0x300b,0x3242)", (0x300b, 0x3242)),
        ("s5kjn5(0x0000,0x38e5)", (0x0000, 0x38e5)),
        ("ov50e(0x300b,0x5045)", (0x300b, 0x5045)),
        ("ovx8000(0x300a,0x5650)", (0x300a, 0x5650)),
        ("ovx8000(0x300b,0x5650)", (0x300b, 0x5650)),
        ("ovx8000(0x300a,0x5647)", (0x300a, 0x5647)),
        ("ovx8000(0x300b,0x5647)", (0x300b, 0x5647)),
        ("ovx8000(0x300a,0x5608)", (0x300a, 0x5608)),
        ("ovx8000(0x300b,0x5608)", (0x300b, 0x5608)),
        ("ovx8000(0x300b,0x5043)", (0x300b, 0x5043)),
        ("ovx8000(0x300a,0x5045)", (0x300a, 0x5045)),
    ]:
        n1 = struct.pack("<I", vals[0])
        n2 = struct.pack("<I", vals[1])
        pos = 0
        while True:
            i = blob.find(n2, pos)
            if i < 0: break
            if n1 in blob[max(0, i-16):i]:
                print(f"  MATCH {tag} @{hex(data_off+i)}: {blob[max(0,i-48):i+32].hex()}")
                break
            pos = i + 4

    # 通用兜底: 搜索所有 0x0000300a / 0x0000300b 且后面紧跟非零 16-bit Chip ID (0x1000..0xffff) 的位置
    for reg in (0x300a, 0x300b):
        n = struct.pack("<I", reg)
        pos = 0
        found = 0
        while found < 5:
            i = blob.find(n, pos)
            if i < 0: break
            if i + 12 <= len(blob):
                v1, v2 = struct.unpack_from("<II", blob, i + 4)
                if (0x1000 <= v1 <= 0xffff and v1 != reg + 1) or (0x1000 <= v2 <= 0xffff and v2 != reg + 1):
                    print(f"  GENERIC reg={hex(reg)} @{hex(data_off+i)}: prev32={blob[max(0,i-32):i].hex()} cur+24={blob[i:i+24].hex()}")
                    found += 1
            pos = i + 4

for fn in [
    "com.qti.sensormodule.bixi_sunny_ov32b40_front_i.bin",
    "com.qti.sensormodule.bixi_ofilm_s5kjn5_ultra_i.bin",
    "com.qti.sensormodule.bixi_sunny_ovx8000_wide_i.bin",
]:
    scan_driver_data(fn)
PY
