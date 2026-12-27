# Denial Mobile — Xiaomi MIX Flip 2 (`bixi`) 适配工程

本项目旨在将 [Denial](https://denialwm.org/)（[Denial Mobile](https://denialwm.org/zh-cn/mobile/)）与共享主线内核 [linux-perpetua](https://github.com/denialwm/linux-perpetua) 移植到 **Xiaomi MIX Flip 2 (`bixi`, SM8750)**，并推进到日常可用级别。

## 仓库拓扑（方案 A）

| 仓库 | 分支 | 用途 |
| :--- | :--- | :--- |
| [Akenari011/denial-xiaomi-bixi](https://github.com/Akenari011/denial-xiaomi-bixi) | `main` | 本协调仓：真机测绘档案 (`record.md`)、手机端采集脚本、DTS 草案与 CI 构建流水线 |
| [Akenari011/linux-perpetua](https://github.com/Akenari011/linux-perpetua/tree/bixi) | `bixi` | 主线内核移植：`devices/bixi/`、`sm8750-xiaomi-bixi.dts`、内外屏 Panel 驱动与硬件修复 |
| [Akenari011/phonewave](https://github.com/Akenari011/phonewave/tree/bixi) | `bixi` | 用户态硬件适配：`devices/bixi/`、固件打包规则、UCM 音频、`dmail` 基带配置与 `init_boot` 打包 |
| [Akenari011/denial](https://github.com/Akenari011/denial/tree/bixi) | `bixi` | 合成器改造：折叠屏翻盖双屏策略（`output_policy.rs` / `lid_switch.rs` / 外屏触控与 UI） |

---

## ⚠️ 重要安全红线（当前：B 槽 SukiSU Root / 暂无电脑）

1. **只读测绘安全，严禁无电脑刷写**：在手上没有电脑（无法使用 `fastboot` 救援）的情况下，**严禁执行任何 `dd` 写分区操作，也严禁修改活动槽位 (`set_active`)**。
2. **保留 B 槽作为原厂救援槽**：当前手机运行在 **slot `_b`**。未来所有 Linux/Denial 测试都将以 **slot `_a`** 作为实验槽，`_b` 槽原厂 Android + SukiSU 保持原封不动。
3. **警惕小米单槽空分区陷阱**：小米部分新机型非活动槽位（此处为 `_a`）可能存在未刷入数据的空白分区（如 `vendor_boot_a`、`dtbo_a`、`imagefv_a`）。切换槽位前必须完成双槽对比审计，并在写入前先从 `_b` 槽补齐缺失分区。
4. **切勿公开上传私有备份**：`private-backups/` 目录包含机密或特定于本机的分区备份（尤其是 `persist`、`modemst*` 等，如自行额外备份时），**绝对不要提交到公开 GitHub 仓库**；只需传回脱敏后的 `bixi-survey-share.tar.gz`。

---

## Stage 0：在手机端采集硬件测绘数据（无需电脑）

手机已具备 SukiSU Root，你可以直接在手机上使用 **Termux**（或 MT 管理器 / 任意终端 App）执行纯只读采集脚本：

```sh
# 1. 下载脚本（或从浏览器下载后放到 /sdcard/Download/）
curl -fsSL -o /sdcard/Download/stage0_collect.sh \
  https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/main/scripts/stage0_collect.sh
curl -fsSL -o /sdcard/Download/capture_lid_event.sh \
  https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/main/scripts/capture_lid_event.sh

# 2. 以 root 权限运行全量只读测绘与分区备份
su -c sh /sdcard/Download/stage0_collect.sh

# 3. 捕获翻盖霍尔传感器事件（运行后 10 秒内合上并打开一次盖子）
su -c sh /sdcard/Download/capture_lid_event.sh
```

运行完成后会在 `/sdcard/Download/bixi-stage0/` 生成：
- `bixi-survey-share.tar.gz`：**脱敏测绘包**（约数百 KB，含 `fdt.dtb`、`iomem`、`bootconfig`、`ab_partition_audit.txt`、硬件拓扑与固件清单），可直接上传分析。
- `private-backups/`：**关键启动分区镜像备份**（`boot_a/b`、`init_boot_a/b`、`vendor_boot_a/b`、`dtbo_a/b`、`vbmeta*`），请妥善留存在手机本地或私有云盘中，**不要上传到公开仓库**。

---

## Stage 2 推进现状（云端已完成代码编写与本地验证）

- **主线内核（`Akenari011/linux-perpetua` `bixi` 分支）**：已集成 PMIH0108 Haptics、双屏 Panel 绑定与驱动（内屏 `1224x2912` 4-lane + 外屏 `1208x1392` 2-lane，均支持 120/60 Hz DSC Command Mode）、Synaptics S3910P + Goodix GT9916 触摸、双 BQ27Z561 电量计、3x CS35L43 TDM 功放 + LPASS DMIC 以及小米真机 `adspslpi_mem` / `cont_splash_mem` 保留内存；`devices/handoff/test` 已用真机 `/sys/firmware/fdt` 与 `0xa8010000 0xaa3affff` 实测通过（`exit 0`）。
- **Userspace（`Akenari011/phonewave` `bixi` 分支 @ `9d11609`）**：已提交 `70-bixi-touchscreen.rules`（`WL_OUTPUT=DSI-1/DSI-2`）、`70-hapticd-qcom-spmi-haptics.rules`、`bixi.conf`（logind 忽略盖子/电源键）、`51-bixi-audio.conf`、精简后的 `Xiaomi-MIX-Flip-2.m4` AudioReach 拓扑（仅包含 DTS 启用的 `SECONDARY_TDM_RX_0` 与 `VA_CODEC_DMA_TX_0`）、SM8750 ALSA UCM2 配置（`conf.d/sm8750/Xiaomi-MIX-Flip-2.conf` + `Qualcomm/sm8750/Xiaomi-MIX-Flip-2/HiFi.conf`）以及完整打包骨架 `devices/bixi/boot/`（`build-boot.sh` + `tail/{phone.conf,stock-firmware.conf}`）；`udevadm verify` 与 `phonewave/image/tests/*` 全部通过。
- **合成器（`Akenari011/denial` `bixi` 分支 @ `cb067a1`）**：已提交翻盖开合盖 `DSI-1` / `DSI-2` 互斥切屏策略（`output_policy.rs`）及绑定 `WL_OUTPUT` 屏熄灭时的触控事件隔离（`wayland_frontend/input.rs`），CI Run [`50130902758`](https://github.com/Akenari011/denial-xiaomi-bixi/actions/runs/50130902758) `678 passed`。
- **主线内核 Linux 7.4 & 小米/酷态科 67W MiPPS 私有快充（`Akenari011/linux-perpetua` `bixi-kernel-v7.4-110-mi67w` @ `cdfe785bc`，Release [`bixi-k110-v7.4-mi67w`](https://github.com/Akenari011/denial-xiaomi-bixi/releases/tag/bixi-k110-v7.4-mi67w)）**：已升级至 `perpetua/v7.4`（`7.4.0-devices19-bixi`），实现 `xiaomi_mca_chg` 5V UVDM 双向 HMAC-SHA256 认证（解锁 `5000..11000 mV @ 6100 mA` MiPPS）与纯 Rust `sc8541_charger_rs` 主从双 2:1 电荷泵并联 + 零延迟芯片 ADC 先导恒压防超调（实测边用边充双电芯净输入 `+39.6W / 9.27A`，高电量平滑单泵收尾）。
- **宿主机折叠唤醒、容器保留冻结防杀与 Wi-Fi 7 热点加速固化**：配套 [`scripts/bixi-fold-power-guard.py`](scripts/bixi-fold-power-guard.py)、[`scripts/bixi-hotspot-ctl`](scripts/bixi-hotspot-ctl) 与一键安装脚本 [`scripts/install-bixi-host-tuning.sh`](scripts/install-bixi-host-tuning.sh)（ADSP `oem_hinge_angle` `ENABLE_ON_CHANGE` 合盖外屏 `DSI-2` 自动唤醒、Oryon 384MHz 空闲降频、Droidloom 保留 `cached_apps_freezer=enabled` 防杀、Wi-Fi 7 80/160MHz 1MB A-MPDU + 6 核 Oryon RPS/BBR + OpenWrt `http://10.42.0.1` 局域网访问）。
- **真机准备与刷机回滚指南**：已由手机端归档全量私有固件（`/sdcard/Download/bixi-stage0/private-firmware-vault.tar.gz`），配套 PC 端 Vault 整理脚本 [`scripts/prepare_vault_tail.sh`](scripts/prepare_vault_tail.sh) 与完整 Slot A 联调 / Slot B 回滚手册 [`docs/SLOT_A_BRINGUP_RUNBOOK.md`](docs/SLOT_A_BRINGUP_RUNBOOK.md)。

## 手机端下一步只读核实与固件提取清单（仅在需要进一步实机数据时运行）

1. **测量合盖传感器 GPIO 209 电平极性（只读，安全）**：
   ```sh
   curl -fsSL -o /sdcard/Download/check_hall_gpio209.sh \
     https://raw.githubusercontent.com/Akenari011/denial-xiaomi-bixi/main/scripts/check_hall_gpio209.sh
   su -c sh /sdcard/Download/check_hall_gpio209.sh
   ```
   确认开盖/合盖时 `gpio209` 是 `hi` 还是 `lo`，再决定在 DTS 中加入 `ACTIVE_LOW` 还是 `ACTIVE_HIGH` 的 `SW_LID` 按键（避免极性写反导致内屏开机黑屏）。
2. **真机固件与音频校准提取清单**（仅作私有打包 `phonewave` 镜像输入，切勿公开上传）：
   - `/vendor/firmware_mnt/image/`：`adsp*`、`cdsp*`、`soccp.mbn`、`ipa_fws*`、`fw_ipa_gsi_5.5_p.elf`、`peach/`
   - `/vendor/firmware/`：`gen80000_aqe.fw`、`gen80000_gmu.bin`、`gen80000_sqe.fw`
   - `/odm/firmware/`：`gen80000_zap.mbn`、`vpu35_4v.mbn`、`cs35l43-dsp1-spk-prot.wmfw`、`{B,TB,TF}-cs35l43-dsp1-spk-prot.bin`、`goodix_*_bixi.bin`、`o8/synaptics_spi_bixi.img`
   - `/vendor/bt_firmware/`、`/vendor/modem_firmware/`、`/mnt/vendor/persist`（确认是否存在扬声器校准）与 `/odm/etc/`

> 再次提醒：Slot B 始终保留原厂系统作为保底救援槽，**严禁在任何情况下触碰或覆盖任何 `_b` 分区**。
