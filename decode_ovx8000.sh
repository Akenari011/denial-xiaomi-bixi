#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
import os, re, struct

base = "/run/stock-firmware/odm/lib64/camera"

def inspect_bin(fn, hints):
    d = open(os.path.join(base, fn), "rb").read()
    print(f"\n================ {fn} ({len(d)}B) ================")
    # 1. 解析 Chromatix 顶层段表: Header 在 0x00, 找 "sensorDriverData" 及其前面的偏移/大小表
    # 看看前 0x260 字节的 ASCII 与 u32 结构
    idx_sd = d.find(b"sensorDriverData")
    print(f"  header[0x00..0x60]: {d[:0x60].hex()}")
    # 打印 0x100..0x240 中含段名与相邻整数
    for kw in [b"cameraModuleData", b"sensorDriverData", b"actuatorDriver", b"EEPROMDriverData", b"OISDriver"]:
        p = d.find(kw)
        if p >= 0:
            # 看看它前面 16B 和后面 32B
            print(f"  sec {kw.decode():18s} @{hex(p)}: prev={d[p-16:p].hex()} next={d[p+len(kw):p+len(kw)+24].hex()}")

    # 2. 在整个文件里找所有出现传感器短名或寄存器特征的位置 (如 0x300a/0x300b + 常见 8-bit slave 地址 0x20/0x6c/0x6e/0x7a/0x5a)
    # 高通 Chromatix 序列化的 SensorSlaveInfo:
    #   sensorName (len + string) 后面紧跟 slaveAddress(u32), i2cFrequencyMode(u32), regAddrType(u32), regDataType(u32), sensorIdInfo(regAddr u32, sensorId u32, mask u32)...
    short = fn.replace("com.qti.sensormodule.", "").replace(".bin", "").encode()
    # 找短名在文件中的所有出现，并打印每个出现前 16B 和后 120B (排除 0x6d 文件头)
    pos = 0
    hits = []
    while True:
        i = d.find(short, pos)
        if i < 0: break
        hits.append(i)
        pos = i + 1
    print(f"  short name hits: {[hex(x) for x in hits]}")
    # 也搜不含 bixi_ 的型号短名
    for h in hints:
        hb = h.encode()
        pos = 0
        hlocs = []
        while len(hlocs) < 8:
            i = d.find(hb, pos)
            if i < 0: break
            hlocs.append(i)
            pos = i + len(hb)
        print(f"  hint '{h}' hits: {[hex(x) for x in hlocs]}")
        for loc in hlocs:
            # 跳过纯文件头与大段开头，找紧跟 u32 slaveAddress (0x10..0xf0) 的位置
            tail = d[loc:loc+128]
            # 过滤掉纯 ASCII 路径或重复名
            if loc > 0x200:
                print(f"    @{hex(loc)}: str={re.findall(rb'[A-Za-z0-9_.-]{3,}', tail[:48])[:4]}")
                print(f"       hex={tail[:104].hex()}")

inspect_bin("com.qti.sensormodule.bixi_sunny_ov32b40_front_i.bin", ["ov32b40"])
inspect_bin("com.qti.sensormodule.bixi_ofilm_s5kjn5_ultra_i.bin", ["s5kjn5"])
inspect_bin("com.qti.sensormodule.bixi_sunny_ovx8000_wide_i.bin", ["ovx8000", "ov50e", "gt9764", "ak7316"])
PY
