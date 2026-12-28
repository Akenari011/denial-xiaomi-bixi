#!/usr/bin/env python3
"""Safe Slot-A online (Denial Linux) upgrader for bixi-cam-lp-v4.8 kernel (7.4.0+).

- Never touches Slot B (boot_b / init_boot_b / super / persist).
- Never touches steinerd_v5, braun_v44, KeyMint, gf3626, or HiFi.conf.
- Upgrades over v4.7a (14 upstream SM8750-safe improvements from @taygoth PR #370 & #251):
  * WCN7860 PCIe dynamic Gen1<->Gen2 bandwidth scaling (pcie-qcom SM8750 domain 0
    link_speed_ready/change_link_speed + pcie/bwctrl + MHI bw_scale + ath12k QMI/PCI),
    respecting qcom,disable-aspm while allowing firmware link speed switching.
  * WCN7860 QDSS_TRACE_SAVE_IND handling + WoW/MHI/mac80211 suspend/resume hardening
    (skip MHI/WLAN teardown races, preserve WoW state across s2idle).
  * PMIC GLink wakeup filter & deferred non-wakeup dispatch (fixes SM8750 s2idle
    USB plug/unplug dwc3-qcom hard reboot while keeping xiaomi_mca_aux intact),
    plus qcom_battmgr, ucsi_glink, and QRTR SMD/AF_QRTR wake robustness fixes.
  * Preserves all v3..v4.7a fixes (cold-boot black screen root fix, 19.2 MHz
    pure-crystal zero-stripe ov50e40, PLL0 hardening, frame-synced zero-flicker
    AMOLED wake, dual GT9764 park_pos=512 silent ramp, vreg_bob2 3.288V HPM,
    67W MiPPS, VoLTE, haptics).
- Full 96 MiB boot_a backup + full readback SHA-256 verification with automatic
  rollback on mismatch.
"""
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

KERNEL_REL = "7.4.0+"
BASE_URL = "https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/bixi-cam-lp-v4"
IMG_ZST_SHA256 = "15f6125ce12106fa10192265a30846d6be44fb6fa027b34b336c34cabe08c748"
IMG_RAW_SHA256 = "d80709999f565b464080bd71b3b092d7cc21d5ad0bd24e85ac1f273b9ec3d311"
TREE_SHA256 = "40311b8568e0c8fdb635787ae1ba411fd06fe98925f6c33e7297534349600ba4"
TEEFP_SHA256 = "c87dd76ee6bbaf18fe0e4583360d5525f46203a1cf1343b37a6ec4cab2093969"
PATCH_URL = "https://github.com/Akenari011/denial-xiaomi-bixi/releases/download/bixi-k102-boot-2/patch-boot-gki"
PATCH_SHA256 = "028e22da7d7d3376949554cdab8e05e7183032cd457209a1a26761e8880c4297"
BOOT_PART_SIZE = 100663296  # 96 MiB

BRAUN_SENSORS = {
    "ov50e40.toml": (
        "# OmniVision OVX8000 (bixi main): gain is code / 256 from 0x0100 (1x); cap AE at 16x.\n"
        "black = 64\n"
        "white = 1000\n"
        "analogue_gain = { m0 = 1, c0 = 0, m1 = 0, c1 = 256 }\n"
        "max_gain = 16\n"
    ),
    "ov32b40.toml": (
        "# OmniVision OV32B40 (bixi front): gain is code / 256; cap AE at 8x.\n"
        "black = 64\n"
        "white = 1000\n"
        "analogue_gain = { m0 = 1, c0 = 0, m1 = 0, c1 = 256 }\n"
        "max_gain = 8\n"
    ),
    "s5kjn5.toml": (
        "# Samsung S5KJN5 (bixi ultrawide): gain is code / 32; cap AE at 8x.\n"
        "black = 64\n"
        "white = 1000\n"
        "analogue_gain = { m0 = 1, c0 = 0, m1 = 0, c1 = 32 }\n"
        "max_gain = 8\n"
    ),
}


def sha256_file(path: Path, limit: int | None = None) -> str:
    h = hashlib.sha256()
    rem = limit
    with open(path, "rb") as f:
        while True:
            chunk_sz = 1048576 if rem is None else min(1048576, rem)
            if chunk_sz <= 0:
                break
            buf = f.read(chunk_sz)
            if not buf:
                break
            h.update(buf)
            if rem is not None:
                rem -= len(buf)
    return h.hexdigest()


def download_verified(
    url: str,
    dst: Path,
    expected_sha: str,
    reuse_dirs: tuple[Path, ...] = (),
) -> None:
    if dst.is_file() and sha256_file(dst) == expected_sha:
        print(f"  [缓存命中] {dst.name} ({expected_sha[:12]}...)")
        return
    part = dst.with_suffix(dst.suffix + ".part")
    for rdir in reuse_dirs:
        cand = rdir / dst.name
        if cand.is_file() and sha256_file(cand) == expected_sha:
            shutil.copyfile(cand, part)
            if sha256_file(part) != expected_sha:
                part.unlink(missing_ok=True)
                continue
            part.replace(dst)
            print(f"  [复用缓存] {dst.name} <- {rdir} ({expected_sha[:12]}...)")
            return
    print(f"  [下载中] {dst.name} ...")
    subprocess.run(
        ["curl", "-fSL", "--retry", "3", "--connect-timeout", "15", "-o", str(part), url],
        check=True,
    )
    got = sha256_file(part)
    if got != expected_sha:
        part.unlink(missing_ok=True)
        raise RuntimeError(f"SHA-256 校验失败: {dst.name} (期望 {expected_sha}, 实际 {got})")
    part.replace(dst)
    print(f"  [校验通过] {dst.name} ({got[:12]}...)")


def find_boot_a() -> Path:
    for cand in ("/dev/disk/by-partlabel/boot_a", "/dev/block/by-name/boot_a"):
        p = Path(cand)
        if p.exists():
            return p
    raise RuntimeError("未找到 boot_a 分区设备 (/dev/disk/by-partlabel/boot_a)")


def ensure_tool(name: str, pkg: str) -> str:
    for cand in (shutil.which(name), f"/usr/bin/{name}", f"/system/bin/{name}"):
        if cand and os.access(cand, os.X_OK):
            return cand
    if shutil.which("pacman"):
        print(f"==> 正在安装 {pkg} ...")
        subprocess.run(["pacman", "-Sy", "--noconfirm", "--needed", pkg], check=True)
        found = shutil.which(name)
        if found:
            return found
    raise RuntimeError(f"未找到 {name}，请先安装 {pkg}")


def copy_fw(src: Path, dst: Path) -> None:
    if not src.is_file():
        raise RuntimeError(f"缺少宿主机固件文件: {src}")
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dst)
    os.chmod(dst, 0o644)


def atomic_install(src: Path, dst: Path, mode: int = 0o644) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(f".{dst.name}.tmp.{os.getpid()}")
    shutil.copyfile(src, tmp)
    os.chmod(tmp, mode)
    tmp.replace(dst)


def main() -> int:
    if os.geteuid() != 0:
        print("请使用 sudo 运行。", file=sys.stderr)
        return 1

    cmdline = Path("/proc/cmdline").read_text(encoding="utf-8", errors="ignore")
    if "androidboot.slot_suffix=_b" in cmdline:
        print("错误: 当前运行在 Slot B，拒绝执行 Slot A 在线刷机！", file=sys.stderr)
        return 1

    boot_a = find_boot_a()
    mkfs_erofs = ensure_tool("mkfs.erofs", "erofs-utils")
    zstd_bin = ensure_tool("zstd", "zstd")
    fw_root = Path("/usr/lib/firmware")
    if not fw_root.is_dir():
        print("错误: 未找到 /usr/lib/firmware，请在 Denial 系统内运行。", file=sys.stderr)
        return 1

    steiner_before = sha256_file(Path("/usr/bin/steinerd"))[:12] if Path("/usr/bin/steinerd").is_file() else "missing"
    braun_before = sha256_file(Path("/usr/bin/braun"))[:12] if Path("/usr/bin/braun").is_file() else "missing"

    cache_dir = Path("/var/cache/bixi-cam-lp-v48")
    reuse_dirs = (
        Path("/var/cache/bixi-cam-lp-v47a"),
        Path("/var/cache/bixi-cam-lp-v47"),
    )
    backup_dir = Path("/var/backups")
    cache_dir.mkdir(parents=True, exist_ok=True)
    backup_dir.mkdir(parents=True, exist_ok=True)

    print("==> 1. 下载并严格校验 bixi-cam-lp-v4.8 正式内核产物 (WCN7860 动态 PCIe 调速 + PMIC GLink/QRTR/WoW s2idle 加固 + v4.7a 全量特性)")
    img_zst = cache_dir / "Image-v48.zst"
    img_path = cache_dir / "Image-v48"
    tree_tar = cache_dir / "bixi-cam-lp-tail-tree-v48.tar.gz"
    teefp_path = cache_dir / "tee-fp.ko"
    patch_bin = cache_dir / "patch-boot-gki"

    download_verified(f"{BASE_URL}/Image-v48.zst", img_zst, IMG_ZST_SHA256)
    download_verified(f"{BASE_URL}/bixi-cam-lp-tail-tree-v48.tar.gz", tree_tar, TREE_SHA256)
    download_verified(f"{BASE_URL}/tee-fp.ko", teefp_path, TEEFP_SHA256, reuse_dirs=reuse_dirs)
    download_verified(PATCH_URL, patch_bin, PATCH_SHA256, reuse_dirs=reuse_dirs)
    os.chmod(patch_bin, 0o755)

    if not (img_path.is_file() and sha256_file(img_path) == IMG_RAW_SHA256):
        img_part = img_path.with_name(f"{img_path.name}.part")
        subprocess.run([zstd_bin, "-df", str(img_zst), "-o", str(img_part)], check=True)
        got = sha256_file(img_part)
        if got != IMG_RAW_SHA256:
            img_part.unlink(missing_ok=True)
            raise RuntimeError(f"解压后 Image SHA-256 异常: {got}")
        img_part.replace(img_path)
    print(f"  [Image 就绪] SHA-256 = {IMG_RAW_SHA256[:12]}... (已内置 v4.8 DTB)")

    with tempfile.TemporaryDirectory(prefix="bixi-cam-lp-v48-work-") as td:
        work = Path(td)
        tree_root = work / "tree"
        tree_root.mkdir()

        print("==> 2. 组装匹配的 7.4.0+ v4.8 tail.erofs")
        subprocess.run(["tar", "-xzf", str(tree_tar), "-C", str(tree_root)], check=True)
        rel_dir = tree_root / KERNEL_REL
        if not (rel_dir / "kernel").is_dir():
            raise RuntimeError(f"tail-tree 缺少 {rel_dir}/kernel")
        for req in (
            "dmail/device.toml",
            "fingerprint/sensor.conf",
            "hapticd/config.json",
            "kernel/drivers/clk/qcom/cambistmclkcc-sm8750.ko.zst",
            "kernel/drivers/media/i2c/ov50e40.ko.zst",
            "kernel/drivers/media/i2c/gt9764.ko.zst",
            "kernel/drivers/input/misc/qcom-spmi-haptics.ko.zst",
            "kernel/drivers/bus/mhi/host/mhi.ko.zst",
            "kernel/drivers/bus/mhi/host/mhi_pci_generic.ko.zst",
            "kernel/net/qrtr/qrtr.ko.zst",
            "kernel/net/qrtr/qrtr-smd.ko.zst",
            "kernel/net/qrtr/qrtr-mhi.ko.zst",
            "kernel/net/mac80211/mac80211.ko.zst",
            "kernel/drivers/net/wireless/ath/ath12k/ath12k.ko.zst",
            "kernel/drivers/net/wireless/ath/ath12k/wifi7/ath12k_wifi7.ko.zst",
            "kernel/drivers/power/supply/qcom_battmgr.ko.zst",
            "kernel/drivers/power/supply/xiaomi_mca_chg.ko.zst",
            "firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-tplg.bin",
            "firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin",
        ):
            if not (rel_dir / req).is_file():
                raise RuntimeError(f"tail-tree 缺少关键配置或模块: {req}")

        fd = rel_dir / "firmware"
        wlan_src = fw_root / "ath12k/WCN7860/hw2.0"
        stock_peach = Path("/run/stock-firmware/modem/image/peach")
        wlan_dst = fd / "ath12k/WCN7860/hw2.0"
        wlan_dst.mkdir(parents=True, exist_ok=True)

        amss_src = None
        for cand in (
            stock_peach / "amss20.bin",
            wlan_src / "amss20.bin",
            wlan_src / "amss.bin",
        ):
            if cand.is_file() and cand.stat().st_size == 6930496:
                amss_src = cand
                break
        if amss_src is None:
            raise RuntimeError("未找到正品 WCN7860 hw2.0 固件 amss20.bin (期望 6930496 字节)")
        copy_fw(amss_src, wlan_dst / "amss.bin")
        print(f"  [OK] WCN7860 amss.bin <- {amss_src} (6930496B hw2.0 正品)")

        def pick_wlan(candidates: tuple[Path, ...], dst_name: str) -> None:
            for sp in candidates:
                if sp.is_file():
                    copy_fw(sp, wlan_dst / dst_name)
                    return
            raise RuntimeError(f"未找到 WLAN 固件 {dst_name}: {[str(c) for c in candidates]}")

        pick_wlan((wlan_src / "aux_ucode20.elf", stock_peach / "aux_ucode20.elf", wlan_src / "aux_ucode.bin"), "aux_ucode.bin")
        pick_wlan((wlan_src / "phy_ucode20.elf", stock_peach / "phy_ucode20.elf", wlan_src / "m3.bin"), "m3.bin")
        pick_wlan((wlan_src / "regdb.bin", stock_peach / "regdb.bin"), "regdb.bin")
        pick_wlan((wlan_src / "qdss.cfg", wlan_src / "qdss_trace_config_v2.cfg"), "qdss.cfg")
        pick_wlan((wlan_src / "board.bin", stock_peach / "bd_o8.elf", wlan_src / "bd_o8.elf", wlan_src / "bdwlan.elf"), "board.bin")

        for rel_fw in (
            "qcom/gen80000_sqe.fw",
            "qcom/gen80000_gmu.bin",
            "qcom/gen80000_aqe.fw",
            "qcom/sm8750/xiaomi/bixi/gen80000_zap.mbn",
            "qcom/sm8750/xiaomi/bixi/vpu35_4v.mbn",
            "qca/gngbtfw20.mbn",
            "qca/gngbtnv20.bin",
            "regulatory.db",
            "regulatory.db.p7s",
        ):
            copy_fw(fw_root / rel_fw, fd / rel_fw)

        cirrus_src = fw_root / "cirrus"
        if cirrus_src.is_dir():
            cirrus_dst = fd / "cirrus"
            cirrus_dst.mkdir(parents=True, exist_ok=True)
            for item in cirrus_src.iterdir():
                if item.is_file():
                    copy_fw(item, cirrus_dst / item.name)

        tail_erofs = work / "tail.erofs"
        subprocess.run(
            [mkfs_erofs, "--quiet", "-b4096", "-zlz4hc", "--all-root", "-T0", str(tail_erofs), str(tree_root)],
            check=True,
        )
        tail_sz = tail_erofs.stat().st_size
        if not (1_000_000 < tail_sz < 55_000_000):
            raise RuntimeError(f"tail.erofs 大小异常: {tail_sz}")
        print(f"  [OK] tail.erofs 组装完成 ({tail_sz / 1048576:.2f} MiB)")

        ts = time.strftime("%Y%m%d_%H%M%S")
        backup_img = backup_dir / f"bixi_boot_a_before_v48_{ts}.img"
        print(f"==> 3. 完整备份当前 boot_a ({boot_a}) -> {backup_img}")
        with open(boot_a, "rb") as src_f, open(backup_img, "wb") as dst_f:
            rem = BOOT_PART_SIZE
            while rem > 0:
                buf = src_f.read(min(1048576, rem))
                if not buf:
                    break
                dst_f.write(buf)
                rem -= len(buf)
            dst_f.flush()
            os.fsync(dst_f.fileno())
        if backup_img.stat().st_size != BOOT_PART_SIZE:
            raise RuntimeError(f"boot_a 备份大小不是 96 MiB: {backup_img.stat().st_size}")
        backup_sha = sha256_file(backup_img)
        print(f"  [备份完成] SHA-256 = {backup_sha}")

        new_boot = work / "boot_new.img"
        print("==> 4. 合成 v4.8 boot_a 镜像 (保持现有 cmdline 含 clk_ignore_unused pd_ignore_unused)")
        subprocess.run(
            [str(patch_bin), str(backup_img), str(img_path), str(new_boot), "--tail", str(tail_erofs)],
            check=True,
        )
        if new_boot.stat().st_size != BOOT_PART_SIZE:
            raise RuntimeError(f"新 boot 镜像大小异常: {new_boot.stat().st_size}")
        with open(new_boot, "rb") as f:
            if f.read(8) != b"ANDROID!":
                raise RuntimeError("新 boot 镜像缺少 ANDROID! 头")
        new_sha = sha256_file(new_boot)
        print(f"  [合成通过] 新 boot_a SHA-256 = {new_sha}")

        print(f"==> 5. 写入 {boot_a} 并执行 96 MiB 回读校验 (绝不触碰 Slot B)")
        try:
            with open(new_boot, "rb") as src_f, open(boot_a, "rb+") as dst_f:
                while True:
                    buf = src_f.read(1048576)
                    if not buf:
                        break
                    dst_f.write(buf)
                dst_f.flush()
                os.fsync(dst_f.fileno())
            os.sync()
            readback_sha = sha256_file(boot_a, limit=BOOT_PART_SIZE)
            if readback_sha != new_sha:
                raise RuntimeError(f"回读不一致 ({readback_sha} != {new_sha})")
        except Exception as exc:
            print(f"!! 写入异常 ({exc})，自动回滚原 boot_a !!", file=sys.stderr)
            if sha256_file(backup_img) == backup_sha:
                with open(backup_img, "rb") as bf, open(boot_a, "rb+") as df:
                    while True:
                        buf = bf.read(1048576)
                        if not buf:
                            break
                        df.write(buf)
                    df.flush()
                    os.fsync(df.fileno())
                os.sync()
                print(f"  [回滚结果] readback={sha256_file(boot_a, limit=BOOT_PART_SIZE)}", file=sys.stderr)
            return 1

        print("==> 6. 同步匹配 vermagic 的 tee-fp.ko、voice.bin 与 braun 传感器参数 (绝不动 steinerd/braun/KeyMint/gf3626)")
        dst_teefp = Path("/usr/lib/bixi/tee-fp.ko")
        if dst_teefp.is_file():
            shutil.copyfile(dst_teefp, backup_dir / f"tee-fp.ko.before_v48_{ts}")
            atomic_install(teefp_path, dst_teefp, 0o644)
            print(f"  [已同步] {dst_teefp}")

        voice_src = rel_dir / "firmware/qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin"
        voice_dst = fw_root / "qcom/sm8750/Xiaomi-MIX-Flip-2-voice.bin"
        if voice_dst.is_file():
            shutil.copyfile(voice_dst, backup_dir / f"Xiaomi-MIX-Flip-2-voice.bin.before_v48_{ts}")
        atomic_install(voice_src, voice_dst, 0o644)
        print(f"  [已同步] {voice_dst} ({voice_src.stat().st_size} B)")

        sensors_dir = Path("/usr/share/braun/sensors")
        if sensors_dir.is_dir():
            for name, content in BRAUN_SENSORS.items():
                target = sensors_dir / name
                if target.exists():
                    shutil.copyfile(target, backup_dir / f"braun_sensor_{name}.before_v48_{ts}")
                tmp = target.with_name(f".{name}.tmp.{os.getpid()}")
                tmp.write_text(content, encoding="utf-8")
                os.chmod(tmp, 0o644)
                tmp.replace(target)
                print(f"  [已更新] {target}")

        steiner_after = sha256_file(Path("/usr/bin/steinerd"))[:12] if Path("/usr/bin/steinerd").is_file() else "missing"
        braun_after = sha256_file(Path("/usr/bin/braun"))[:12] if Path("/usr/bin/braun").is_file() else "missing"
        print(f"  [完好性校验] steinerd={steiner_before}->{steiner_after} braun={braun_before}->{braun_after}")

        print("\n=== 刷入成功！bixi-cam-lp-v4.8 正式内核已写入 boot_a ===")
        print("请执行 sudo reboot 重启进入 v4.8！")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as e:
        print(f"\n[升级中止] {e}", file=sys.stderr)
        raise SystemExit(1)
