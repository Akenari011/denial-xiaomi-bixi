#!/usr/bin/env bash
set -euo pipefail

python3 - <<'PY'
import os, re, struct

base = "/run/stock-firmware/odm/lib64/camera"

def dump_sensormodule(name):
    p = os.path.join(base, name)
    d = open(p, "rb").read()
    print(f"=== {name} ({len(d)}B) ===")
    # Chromatix binary XML/struct 常见 sensorDriverData / slaveInfo:
    # 找出模块名首次出现位置之后 2KB 内的可读字段与整数模式，或用已知字符串做锚点
    # 高通 sensormodule .bin 内部是 zlib/未压缩的 XML 或 Chromatix Header + struct
    # 先看前 512 字节结构头和传感器名附近
    for kw in [b"bixi_sunny_ov32b40_front_i", b"bixi_ofilm_s5kjn5_ultra_i", b"bixi_sunny_ovx8000_wide_i", b"sensorDriverData", b"slaveInfo", b"cameraModuleData"]:
        i = d.find(kw)
        if i >= 0:
            # 找所有出现位置
            locs = []
            pos = 0
            while len(locs) < 4:
                j = d.find(kw, pos)
                if j < 0: break
                locs.append(hex(j))
                pos = j + len(kw)
            print(f"  kw {kw.decode()}: {locs}")

    # 直接打印包含模块短名（如 bixi_sunny_ovx8000_wide_i）之后 256 字节的 u32/u16 摘要
    short = name.replace("com.qti.sensormodule.", "").replace(".bin", "").encode()
    pos = 0
    seen = 0
    while seen < 2:
        i = d.find(short, pos)
        if i < 0: break
        # 跳过头部文件名本身（通常在 offset < 0x400）
        if i > 0x400:
            ctx = d[i:i+220]
            print(f"  data@{hex(i)} ascii:", re.findall(rb"[A-Za-z0-9_.-]{3,}", ctx)[:15])
            print(f"  data@{hex(i)} hex:", ctx[:160].hex())
            seen += 1
        pos = i + len(short)

for fn in [
    "com.qti.sensormodule.bixi_sunny_ov32b40_front_i.bin",
    "com.qti.sensormodule.bixi_ofilm_s5kjn5_ultra_i.bin",
    "com.qti.sensormodule.bixi_sunny_ovx8000_wide_i.bin",
]:
    dump_sensormodule(fn)

print("\n=== 检查 .so 里的传感器/马达 I2C 配置 (使用 .rodata/.data 扫描) ===")
for fn in [
    "com.qti.sensor.bixi_sunny_ov32b40_front_i.so",
    "com.qti.sensor.bixi_ofilm_s5kjn5_ultra_i.so",
    "com.qti.sensor.bixi_sunny_ovx8000_wide_i.so",
    "com.qti.actuator.bixi_ofilm_s5kjn5_gt9764v_ultra_i_actuator.so",
    "com.qti.actuator.bixi_sunny_ovx8000_gt9764ber_wide_i_actuator.so",
]:
    p = os.path.join(base, fn)
    if not os.path.isfile(p): continue
    d = open(p, "rb").read()
    # 读 ELF section headers 找 .rodata 和 .data
    e_shoff = struct.unpack_from("<Q", d, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", d, 58)
    shstr_off = struct.unpack_from("<Q", d, e_shoff + e_shstrndx * e_shentsize + 24)[0]
    secs = {}
    for k in range(e_shnum):
        off = e_shoff + k * e_shentsize
        sh_name, sh_type = struct.unpack_from("<II", d, off)
        sh_addr, sh_offset, sh_size = struct.unpack_from("<QQQ", d, off + 16)
        end = d.find(b"\x00", shstr_off + sh_name)
        sname = d[shstr_off + sh_name:end].decode("ascii", "ignore")
        secs[sname] = (sh_offset, sh_size)
    print(f"SO: {fn} secs={{k: secs[k][1] for k in secs if k in ('.rodata','.data','.data.rel.ro')}}")
    for sn in (".data.rel.ro", ".data", ".rodata"):
        if sn not in secs: continue
        so, sz = secs[sn]
        blk = d[so:so+sz]
        # 搜索传感器/马达名或芯片ID特征: (slaveAddr, regAddr, id) 或可见字符串
        if "actuator" in fn:
            # 找非零 u16/u32 含 0x18 / 0x1c / 0x0c / 0xec / 0xe4 的前 256B
            print(f"  {sn}({sz}B) head:", blk[:128].hex())
        else:
            # 找常见 16-bit 寄存器地址 0x300a / 0x300b / 0x0000 和附近 64B
            for tag, needle in [("300a", b"\x0a\x30"), ("300b", b"\x0b\x30"), ("300c", b"\x0c\x30"), ("5045", b"\x45\x50"), ("5650", b"\x50\x56"), ("5647", b"\x47\x56"), ("3242", b"\x42\x32"), ("38e5", b"\xe5\x38")]:
                idx = blk.find(needle)
                if idx >= 0:
                    print(f"  {sn} hit {tag}@{hex(idx)}: {blk[max(0,idx-16):idx+32].hex()}")
PY

echo "=== 检查 i2c-1 (超广角/gt9764) 与 i2c-7 (CCI0_I2C1 主摄) sysfs 设备 ==="
ls -l /sys/bus/i2c/devices/1-* /sys/bus/i2c/devices/7-* 2>/dev/null || true
lsmod | grep -iE 'gt9764|ov50e|s5kjn5|ov32b|camss|cci' || true
