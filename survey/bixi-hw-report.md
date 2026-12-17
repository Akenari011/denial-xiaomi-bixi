# Xiaomi MIX Flip 2 (bixi) Stage 0 真机硬件测绘报告（已脱敏）

采样系统：HyperOS `OS4.0.4.0.XOHCNXM` (Android 17, Linux `6.6.118`, 活动槽位 `_b`)

## 1. A/B 分区安全性结论
- `boot_a/b`、`init_boot_a/b`、`vendor_boot_a/b`、`dtbo_a/b`、`vbmeta_a/b`、`vbmeta_system_a/b`、`imagefv_a/b`、`abl_a/b`、`xbl_a/b` **双槽全部非空**。
- `_a` 与 `_b` 槽的 `boot` / `vendor_boot` / `dtbo` 哈希不同，说明 `_a` 保留的是上一版本完整 OTA 分区。
- 在开始向 `_a` 槽刷入 Denial 测试前，须用 `_b` 槽同版本（或打包适配）镜像确保固件版本一致性；在无电脑环境下保持 `_b` 槽不动。

## 2. FDT Handoff 关键识别特征
- `model`: `"Qualcomm Technologies, Inc. Bixi based on SM8750"`
- `compatible`: `"qcom,sun-mtp", "qcom,sun", "qcom,sunp-mtp", "qcom,sunp", "qcom,mtp"`
- `bootargs` 特征词：`hwid.project=5`、`msm_drm.dsi_display0=qcom,mdss_dsi_o8_42_02_0a_prim_dsc_cmd:`
- 内核物理内存范围：`0xa8010000 - 0xaa3affff`
- `ramoops` 物理地址：`0xa3500000` (4 MiB: console 2 MiB + pmsg 2 MiB)

## 3. 核实后的精准硬件清单（修正早期推测）
- **音频功放**：已通过真机 FDT 确认为 **3 颗 Cirrus Logic `cs35l43`**（I2C `@40`/`@41`/`@42`，前缀分别为 `B`、`TF`、`TB`）配合 `wcd939x` 编解码器（与 Xiaomi 17 `pudding` 同族）。
- **震动马达**：已确认为高通 PMIC 内置 **`qcom-hv-haptics`**（`pmih010x`），主线 `CONFIG_INPUT_QCOM_SPMI_HAPTICS` 直接支持。
- **GPU**：Adreno 830（使用 `gen80000_{sqe,gmu,aqe}` 固件），主线 Freedreno / Turnip 已支持。
- **Wi-Fi / 蓝牙**：WCN7860 (`peach_v2`, PCI ID `17cb:110e`)，主线 `ath12k` + `hci_qca` 已支持。
- **合盖传感器机制**：原厂 `/dev/input/event*` 在翻盖时不触发 `SW_LID` 按键事件；后续实测证实 `gpio209` 实为无线充中断（`sc96281` `hall-int2`，开关盖保持 `high`），真正翻盖由 ADSP SSC 融合双 IMU（`lsm6dsv_0` + `lsm6dso_1`）与磁力计软霍尔（`ak0991x_soft_hall_0`）得出。经小米 CIT 硬件测试实测切屏迟滞阈值：**完全展开约 `179°`；内屏合盖至约 `5°` 左右被磁传感器识别切换外屏；外屏开盖至 `90°` 时切换回内屏**（需在 `steinerd` / `libssc` -> `SW_LID` 桥接中复现该非对称迟滞状态机）。
- **双屏幕面板**：
  - 内屏 `DSI-1`：`1224x2912`，支持 `24/30/40/60/90/120 Hz`，Command Mode + DSC
  - 外屏 `DSI-2`：`1208x1392`，支持 `60/120 Hz`，Command Mode + DSC
