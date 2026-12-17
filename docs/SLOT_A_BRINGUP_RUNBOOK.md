# Xiaomi MIX Flip 2 (`bixi`) Slot A Bring-up & Slot B Rollback Runbook

> **核心安全原则**：本机当前运行在 **Slot `_b`**（HyperOS `OS4.0.4.0.XOHCNXM` + SukiSU Root），且 `recovery_a` / `recovery_b` 均已刷入 TWRP。**Slot `_b` 全程保持原封不动**作为救援底线；所有 Denial Mobile / Linux Perpetua 实验仅针对 **Slot `_a`**（`boot_a` / `init_boot_a`）与独立的 `denial` 分区（从 `userdata` 尾部无损切出）。

---

## 0. 已就绪的云端产物与分支清单

| 组件 | 仓库 / 分支 / Commit | 已验证产物或检查 |
| --- | --- | --- |
| 内核 | [`Akenari011/linux-perpetua`](https://github.com/Akenari011/linux-perpetua/tree/bixi) `bixi` @ `7320665c0` | CI Run [`50130648107`](https://github.com/Akenari011/denial-xiaomi-bixi/actions/runs/50130648107) 通过，产出 `bixi-kernel-devices-2`；真机 `devices/handoff/test` (`0xa8010000 0xaa3affff`) `exit=0` |
| Userspace | [`Akenari011/phonewave`](https://github.com/Akenari011/phonewave/tree/bixi) `bixi` @ `9d11609` | `devices/bixi/`（含 `boot/build-boot.sh`、`boot/tail/`、`audio/Xiaomi-MIX-Flip-2.m4`、`Xiaomi-MIX-Flip-2` UCM2、`udev`/`logind`/`wireplumber` 配置）；`udevadm verify` 与 `image/tests/*` 通过 |
| 合成器 | [`Akenari011/denial`](https://github.com/Akenari011/denial/tree/bixi) `bixi` @ `cb067a1` | CI Run [`50130902758`](https://github.com/Akenari011/denial-xiaomi-bixi/actions/runs/50130902758) 通过，`cargo test --features flutter --bin deniald` `678 passed; 0 failed` |
| 协调仓 | [`Akenari011/denial-xiaomi-bixi`](https://github.com/Akenari011/denial-xiaomi-bixi) `main` | 本 Runbook、Stage 0 采集脚本与 Vault 整理脚本 |

> **切记**：禁止向 `denialwm/*` 上游仓库同步或提交 PR；禁止触碰 `vbmeta*`、`dtbo*`、`vendor_boot*`、`abl*`、`xbl*`、`persist`、`tz_*`、`hyp_*`、`keymaster_*`、`uefisecapp_*`、`devcfg_*`、`secdata`。

---

## 1. 电脑就位后的准备工作（不改手机分区）

1. 在电脑端安装工具：`adb`、`fastboot`、`m4`、`alsatplg`（`alsa-utils`）、`mkfs.erofs`（`erofs-utils`）、`android-tools` / `python3`、`parted` / `e2fsprogs`（或 `resize2fs`）。
2. 在手机正常开机进入 B 槽系统时，用 USB 连接电脑并拉取本地备份：
   ```sh
   adb pull /sdcard/Download/bixi-stage0 ./bixi-stage0
   ```
   确认本地已有 `private-firmware-vault.tar.gz`（`~459 MiB`，`2934` 个文件）以及 `private-backups/` 中的原厂分区备份：
   - `boot_a`（`/dev/block/sde14`，100663296 B，SHA-256 `1521c12c2e29829af178008eb989c32fb09e3a74990baae66e9e8c9b2d14b9c2`）
   - `boot_b`（`/dev/block/sde49`，100663296 B，SHA-256 `d2d363b2619a90831725bdaab2c9fd966069d1388019ffc832554d830a1d781d`）
   - `init_boot_a`（`/dev/block/sde29`，8388608 B，SHA-256 `d7b03aaae5a73eeeecaea84ccdd4dafd70bfa192dba2206944c806ad4f27c312`）
   - `init_boot_b`（`/dev/block/sde63`，8388608 B，SHA-256 `d5c249016e3fcc5c712abc2231792326aa532c86605685bb573f44f2cb40f54a`）
   并额外确认 `ab_partition_audit.txt` 中所有 A/B 引导分区的原厂校验和留档。

---

## 2. 整理 Vault 与下载 CI 内核产物

1. Clone 四个仓库到工作目录：
   ```sh
   git clone -b main https://github.com/Akenari011/denial-xiaomi-bixi.git
   git clone -b bixi https://github.com/Akenari011/linux-perpetua.git
   git clone -b bixi https://github.com/Akenari011/phonewave.git
   git clone -b bixi https://github.com/Akenari011/denial.git
   ```
2. 准备私有 Vault（`$PHONEWAVE_VAULT/bixi`）：
   ```sh
   export PHONEWAVE_VAULT="$PWD/device-vault"
   export PHONEWAVE_KERNEL="$PWD/linux-perpetua"
   mkdir -p "$PHONEWAVE_VAULT/bixi/stock"
   cp ./bixi-stage0/private-backups/boot_a.img "$PHONEWAVE_VAULT/bixi/stock/boot-template.img"
   sha256sum "$PHONEWAVE_VAULT/bixi/stock/boot-template.img" > "$PHONEWAVE_VAULT/bixi/stock/SHA256SUMS"

   ./denial-xiaomi-bixi/scripts/prepare_vault_tail.sh      ./bixi-stage0/private-firmware-vault.tar.gz      "$PHONEWAVE_VAULT/bixi"
   ```
   > 如缺少 `boot_a.img`，可通过 `adb shell su -c "dd if=/dev/block/by-name/boot_a of=/data/local/tmp/boot_a.img"` 提取后拉回，并与 `1521c12c2e29829af178008eb989c32fb09e3a74990baae66e9e8c9b2d14b9c2` 核对一致。
3. 从 GitHub Actions Run [`50130648107`](https://github.com/Akenari011/denial-xiaomi-bixi/actions/runs/50130648107) 下载产物 `bixi-kernel-devices-2` 并解压到 `./release-bixi/`（确认存在 `./release-bixi/manifest.json`、`artifacts/Image`、`modules-root/`）。

---

## 3. 构建 `boot-2.img`、共享 `init_boot` 与 Denial Rootfs

```sh
export RELEASE_DIR="$PWD/release-bixi"
./phonewave/devices/bixi/boot/build-boot.sh 2

# 按 phonewave/image/README.md 指南构建通用 init_boot 与 userdata.img (Arch/Phonewave + Denial)
cd phonewave
./image/init-boot
./image/build
```

打包完成后：
- `$PHONEWAVE_VAULT/bixi/boot/boot-2.img`：包含 Linux Perpetua 内核（`Image` + 内置 `sm8750-xiaomi-bixi.dtb`）与 `tail.erofs`（内核模块、`Xiaomi-MIX-Flip-2-tplg.bin`、WCN7860 Wi-Fi/BT、Adreno 830 / Iris `vpu35_4v.mbn` 固件及 `boot/tail/` 配置）
- `init_boot` 镜像：通用 early userspace（先带起 `usb0` ECM `10.77.71.2/30` + ACM 串口，再优先寻找 `PARTNAME=denial` 分区挂载根文件系统）
- `userdata.img`：包含 Phonewave + Denial 用户态根文件系统

---

## 4. 为 Denial 准备独立分区（无损保留原厂 Android 数据）

> **为什么不用 Android DSU**：DSU 复用原厂 Android 内核与 `init_boot`，无法测试主线 `linux-perpetua`、`ARM64_FDT_HANDOFF` 或双屏 `panel-xiaomi-bixi`。

`phonewave/image/initramfs/init` 会优先查找 `PARTNAME=denial` 的 GPT 分区。由于真机 `userdata`（`/dev/block/sda34`）是 `sda` 最后一个分区：
1. 重启进入 B 槽或 **TWRP**（推荐在 TWRP 下先做一次完整内部重要数据备份到电脑）。
2. 解密（如使用 TWRP）或先确认 `userdata` 末尾保留足够空余空间后，从 `userdata` 尾部**无损缩小文件系统并分出一段约 16–32 GiB 的新 GPT 分区**，将新分区 `PARTNAME` 命名为 `denial`。
3. 若暂不使用电脑缩容，**严禁**直接往 `userdata` 刷入 `userdata.img`，否则会清空原厂全部应用与数据。

---

## 5. 仅刷入 Slot `_a` 进行首次启动验证

确认当前活动槽位备份齐全后，进入 Fastboot（`音量下 + 电源` 或 `adb reboot bootloader`）：

```sh
# 验证当前活动槽位（应为 b）
fastboot getvar current-slot

# 仅刷入槽位 a 的 boot_a 与 init_boot_a（绝不动 b 槽，绝不刷 vbmeta/dtbo/vendor_boot）
fastboot flash boot_a "$PHONEWAVE_VAULT/bixi/boot/boot-2.img"
fastboot flash init_boot_a /path/to/phonewave-init-boot.img

# 若已创建 PARTNAME=denial 分区，可将转换后的 raw rootfs 写入（也可在 init_boot 救援 SSH 下用 image/install-userdata 写入）
# fastboot flash denial /path/to/userdata.img

# 切换到槽位 a 重启测试
fastboot --set-active=a
fastboot reboot
```

### 连线与日志排查

1. 电脑端查看新出现的 USB RNDIS/ECM 网卡，配置同网段 IP `10.77.71.1/30`，通过 `ssh root@10.77.71.2` 连入（若还未刷入 `denial` rootfs，`init_boot` 会停在内置 rescue shell + SSH + fastbootd）。
2. 首轮上线必检项：
   - `dmesg`：确认 `fdt-handoff`、`panel-xiaomi-bixi`（`DSI-1` 内屏 + `DSI-2` 外屏）、`syna,s3910`、`goodix,gt9916`、`ath12k`、`hci_qca`、`adsp`/`cdsp`/`soccp` 加载情况。
   - `stock-firmware` 日志：确认 `modem_a` 中的 `adsp*` / `cdsp*` 实际 SHA-256，补充到 `devices/bixi/boot/tail/stock-firmware.sha256`。
   - 传感器轴向：竖直拿稳手机，执行 `steinerctl raw accel 25`；若 `+9.8 m/s²` 不在 `+y` 轴，在 `devices/bixi/boot/tail/steinerd/top` 写入正确轴向（`+x` / `-x` / `-y`）。
   - 音频检查：先勿在高音量下测试无保护功放；提取 `crus_calr.bin` / `crus_calr.txt` 并确认 3 颗 `cs35l43`（`B` / `TF` / `TB`）的 TDM slot 对应关系后再接入保护脚本，并逐个测试 `Mic1..3` 确认物理 `DMIC0..5`。

---

## 6. 紧急回滚到 Slot `_b` 原厂 HyperOS

如果 Slot `_a` 卡在 Bootloader、黑屏或无法启动系统，随时可通过以下任一方式秒回原厂 B 槽（B 槽从未被修改）：

- **方法 A（电脑 Fastboot）**：长按 `音量下 + 电源` 进入 Bootloader，执行：
  ```sh
  fastboot --set-active=b
  fastboot reboot
  ```
- **方法 B（双槽 TWRP 无电脑救援）**：长按 `音量上 + 电源` 进入 TWRP -> `Reboot` -> 选择切换回 `Slot B` -> 重启系统即可无缝回到原厂 HyperOS + SukiSU。
