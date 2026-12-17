# Xiaomi MIX Flip 2 (bixi)

Hardware survey and port record following the `linux-perpetua` `add-device` procedure.

## Device

- Codename: `bixi`
- Product: Xiaomi MIX Flip 2 (`2505APX7BC`, CN)
- SoC, and its upstream dtsi: Qualcomm SM8750 (Sun / Snapdragon 8 Elite), `arch/arm64/boot/dts/qcom/sm8750.dtsi`
- SoC vendor: `qcom`

## Recovery

- How to reach the bootloader: `Volume Down + Power` (fastboot); EDL via Qualcomm 9008 cable (note: current setup has **no PC**, so **slot `_b` must remain untouched**).
- Slot that stays stock: **slot `_b`** (currently running `OS4.0.4.0.XOHCNXM`, Android 17, Linux `6.6.118`, SukiSU root).
- Experimental slot (for future Denial bring-up, once fastboot recovery is available): **slot `_a`**.
- Partitions of the boot chain (verified on live device via `stage0_collect.sh`):

| Partition | Size (Bytes) | Blank? | Notes |
| --- | --- | --- | --- |
| `boot_a` / `boot_b` | `100663296` (96 MiB) | No / No | Different hashes across A/B (A holds prior OTA, B holds OS4.0.4.0) |
| `init_boot_a` / `init_boot_b` | `8388608` (8 MiB) | No / No | Non-empty on both slots |
| `vendor_boot_a` / `vendor_boot_b` | `100663296` (96 MiB) | No / No | Non-empty on both slots |
| `dtbo_a` / `dtbo_b` | `25165824` (24 MiB) | No / No | Non-empty on both slots |
| `vbmeta_a` / `vbmeta_b` | `131072` (128 KiB) | No / No | Non-empty on both slots |
| `vbmeta_system_a` / `vbmeta_system_b` | `131072` (128 KiB) | No / No | Non-empty on both slots |
| `imagefv_a` / `imagefv_b` | `50331648` (48 MiB) | No / No | Non-empty on both slots |
| `abl_a` / `abl_b` | `8388608` (8 MiB) | No / No | Identical SHA-256 on A & B |

## Boot chain

- Stock OS observed: `Xiaomi/bixi/bixi:17/CP2A.260605.016/OS4.0.4.0.XOHCNXM:user/release-keys` (`6.6.118-android15-8`)
- Header version; which image carries the kernel, which the ramdisks: Android boot header v4 (4096-byte pages); `boot` carries `Image`, `init_boot` + `vendor_boot` carry ramdisks & DTB.
- Where the bootloader takes the device tree from: `vendor_boot` + `dtbo` (`bixi-sm8750-overlay.dtbo`)
- AVB: `androidboot.vbmeta.device_state = "unlocked"`
- `devices/boot` adapter: `android-gki`

## Bootloader tree

- Captured from live rooted device (`/sys/firmware/fdt`, 932,334 bytes, sha256 `8e9...` local survey)
- Root compatible: `"qcom,sun-mtp", "qcom,sun", "qcom,sunp-mtp", "qcom,sunp", "qcom,mtp"`
- Model: `"Qualcomm Technologies, Inc. Bixi based on SM8750"`
- `qcom,board-id`: `<0x40008 0x0>`
- Boot argument words that name the device:
  - `hwid.project=5`
  - `msm_drm.dsi_display0=qcom,mdss_dsi_o8_42_02_0a_prim_dsc_cmd:`
  - `msm_drm.dsi_display1=qcom,mdss_dsi_o8_42_02_0a_sec_dsc_cmd:`
  - `swinfo.fingerprint=bixi:15/OS4.0.4.0.XOHCN:user`
- Kernel physical range (`/proc/iomem`): `0xa8010000 - 0xaa3affff` (`Kernel code` `0xa8010000-0xa9cfffff`, `Kernel data` `0xaa110000-0xaa3affff`)
- Ramoops region in FDT: `0xa3500000` size `0x400000` (console 2 MiB, pmsg 2 MiB)

## Reference kernel

- Tree and exact base: [MiCode/Xiaomi_Kernel_OpenSource `bixi-v-oss`](https://github.com/MiCode/Xiaomi_Kernel_OpenSource/tree/bixi-v-oss) (6.6.56) + [`MiCode/kernel_devicetree`](https://github.com/MiCode/kernel_devicetree/tree/bixi-v-oss) + [`MiCode/vendor_qcom_opensource_display-devicetree`](https://github.com/MiCode/vendor_qcom_opensource_display-devicetree/tree/bixi-v-oss)
- Live hardware verified from `/sys/firmware/fdt` & sysfs:
  - **Inner display (`card0-DSI-1`)**: `qcom,mdss_dsi_o8_42_02_0a_prim_dsc_cmd`, 1224x2912 (modes: 120/90/60/40/30/24 Hz), `panel0-backlight` (max 16383), Synaptics `S3910P` (`synaptics,tcm-spi` on `spi@a88000`, IRQ GPIO 162, RST GPIO 161)
  - **Cover display (`card0-DSI-2`)**: `qcom,mdss_dsi_o8_42_02_0a_sec_dsc_cmd`, 1208x1392 (modes: 120/60 Hz), `panel1-backlight` (max 16383), Goodix Berlin D (`goodix,brl-d` on `spi@888000`, IRQ GPIO 88, RST GPIO 92, IOVDD GPIO 89)
  - **GPU**: Adreno 830 (`gen80000_sqe.fw`, `gen80000_gmu.bin`, `gen80000_aqe.fw`)
  - **Audio**: `qcom,wcd939x-codec` + `qcom,wcd939x-i2c@e` + **3x `cirrus,cs35l43`** on I2C `0x980000` (`@40` prefix `B` RST GPIO 83 / IRQ 84, `@41` prefix `TF` RST GPIO 107 / IRQ 66, `@42` prefix `TB` RST GPIO 118 / IRQ 59)
  - **Haptics**: `qcom-hv-haptics` (`pmih010x@7`, `qcom,hv-haptics@f000`)
  - **USB-C**: `dwc3@a600000` with `maximum-speed = "high-speed"` + `eusb2_phy@88e3000` (USB 2.0 HS only; no DisplayPort video out)
  - **Wi-Fi / BT**: `qcom,cnss-peach` (`supported-ids = <0x110e>`, WCN7860) + `qcom,peach-bt` (peach firmware in `/vendor/firmware_mnt/image/peach`)
  - **Battery & Charging**: Dual `bq27z561` (`@55` on separate buses, 3900 + 1265 mAh) + `sc8541_master@6a` / `sc8541_slave@6c` + `sc96281@33` wireless
  - **Lid / Hall**: Not emitted as `EV_SW SW_LID` on `/dev/input/event*` in stock kernel; uses ADSP `hallstate` SMP2P (`hallstate-out`) and GPIO 209 (`hall_int_default`).

## Device tree nodes left out in step 1

| Node | Needs |
| --- | --- |
| `dsi_o8_42_02_0a_prim_dsc_cmd` & `sec` | Mainline DRM panel drivers + `deniald` clamshell/flip display policy |
| `cirrus,cs35l43` x3 & `wcd939x` | Audio topology + UCM2 profile + ACDB verification |
| `xiaomi,xiaomi-fp` (`O8_n1_141`) | Userspace MITEE/QTEE fingerprint service |
| MCA charging (`sc8541`, `sc96281`) | Replaced initially by mainline `qcom_battmgr` + `bq27xxx` |

## Verified Stage 2 Corrections (from live `fdt.dtb` & `fw_lists`)

- **Reserved memory**: `adspslpi_mem` spans `69.5 MiB` (`0x9ee00000` size `0x4580000`, ending at `0xa3380000`, immediately below `ramoops@a3500000`); `trust_ui_vm_mem` is `0x5000000` at `0xf3800000`; `oem_vm_mem` is `0x3800000` at `0xf8800000`; `cont_splash_mem` is `0x2b00000` at `0xfc800000`.
- **Displays**: Inner `1224x2912` on `&mdss_dsi0` (4 lanes, `vci=vreg_l13b_3p0`, `vddio=vreg_l2g_1p8`, `vddd=tlmm 119`, `reset=tlmm 117`, TE `gpio86`); Cover `1208x1392` on `&mdss_dsi1` (2 lanes `<0 1>`, `vci=vreg_l8b_3p0`, `vddd=vreg_l11b_1p1`, `vddio=tlmm 109`, `reset=tlmm 110`, TE `gpio87`). Both are DSC 1.2 10bpc 8bpp Command Mode.
- **Audio**: Stock FDT sets `wcd939x-codec` `status = "disabled"` (`qcom,wcd-disabled = <1>`) and `qcom,tdm-max-slots = <4>`. Three `cirrus,cs35l43` amplifiers on `&i2c_hub_0` (`@40` `B`, `@41` `TF`, `@42` `TB`) use `SECONDARY_TDM_RX_0` (4x32-bit TDM) plus LPASS DMIC01/23/45 enabled by TLMM GPIOs `182, 183, 201`.
- **DT handoff host check**: `devices/handoff/test` passed (`exit 0`) against live `/sys/firmware/fdt` with `0xa8010000 0xaa3affff` (`16 ranges, 47 reservations`).
- **Live Lid/GPIO polarity verification (`hall_gpio209_check.txt`, 03:02 CST)**:
  - `gpio209` stayed `in high func0 2mA pull up` across OPEN, CLOSED, and RE-OPENED states (it is the wireless charger `sc96281` `hall-int2`, **not** the clamshell lid switch; must not be wired as `SW_LID`).
  - No AP TLMM GPIO tracks the hinge directly; stock Android fuses dual IMUs (`lsm6dsv_0` + `lsm6dso_1`) with a secondary magnetometer soft-hall (`ak0991x_soft_hall_0`) inside the **ADSP Sensor SubSystem (SSC / `qti_qmi_sensor_v2`)** (`sns_flip_status.json` & `sns_oem_hinge_angle.json` -> `oem_hinge_angle`).
  - **Stock CIT hardware-test switching hysteresis (observed on-device)**:
    - Fully unfolded: `~179°`
    - Inner -> Cover (closing): triggers at `~5°` via magnetic soft-hall detection (`ak0991x_soft_hall_0` / `sns_flip_status`)
    - Cover -> Inner (opening): triggers at `90°` hinge angle
    - Asymmetric `~5° / 90°` hysteresis prevents display oscillation across partial-fold angles and matches `SW_LID` emission requirements for `deniald`.
- **Additional Firmware & Calibration Inventory (`extra_fw_and_sensors.txt`)**:
  - **CS35L43 Factory Calibration**: `/mnt/vendor/persist/audio/crus_calr.bin` & `crus_calr.txt` (plus `/odm/etc/acdbdata/Mi/Mi_acdb_cal.acdb` and `/odm/etc/audio/sku_sun/mixer_paths_sun_mtp.xml`).
  - **Bluetooth / UWB (`/vendor/bt_firmware/image/`)**: `brhbtfw{10,20}.{tlv,mbn,ver}`, `brhbtnv{10,20}.*`, `gngbtfw{10,20}.*`, `gngbtnv{10,20}.*`, `gnguwbfw{10,20}.mbn`.
  - **Modem (`/vendor/modem_firmware/image/`)**: `modem.mdt`, `modem_dtb.mdt`, `modemr.jsn`, `modemuo.jsn`, `qdsp6m.qdb`, `modem_pr/mcfg/` & `modem_pr/so/`.
  - Verified display power & reset polarity during lid transitions: OPEN drives inner `gpio119=high, gpio117=high` and cover `gpio109=low, gpio110=low`; CLOSED flips inner `gpio119=low, gpio117=low` and cover `gpio109=high, gpio110=high`, confirming `GPIO_ACTIVE_LOW` on both reset lines and `enable-active-high` on both fixed regulators.

## Features

| Feature | Reference kernel | This kernel | Item |
| --- | --- | --- | --- |
| Display (Inner) | works (1224x2912, 24-120 Hz) | Stage 2 built (CI Run `50130648107`) | `panel-xiaomi-bixi.c` |
| Display (Cover) | works (1208x1392, 60/120 Hz) | Stage 2 built + `deniald` tested (CI Run `50130902758`) | `panel-xiaomi-bixi.c` + `deniald` |
| Touch (Inner / Cover) | works (synaptics_tcm / goodix_ts) | Stage 2 built + `70-bixi-touchscreen.rules` | `syna,s3910` + `goodix,gt9916` |
| Storage | works (UFS) | Stage 2 built | `&ufs_mem_hc` + `ufs-boot-lpm=on` |
| USB (Device / Host) | works (USB 2.0 HS only) | Stage 2 built | `&usb` HS-only + `runtime-pm-auto` |
| USB-C Video Out | none (hardware disabled) | none | |
| Wi-Fi | works (WCN7860 peach) | Stage 2 built + vault packaging scripted | `wcn7860-pmu` + PCIe0 |
| Bluetooth | works (WCN7860 peach) | Stage 2 built + vault packaging scripted | `uart14` + `qca/gng*` |
| Audio | works (LPASS DMIC + 3x cs35l43) | Topology + SM8750 UCM2 wired | `Xiaomi-MIX-Flip-2.m4` + `HiFi.conf` |
| Haptics | works (PMIH0108 HAP530) | Stage 2 wired | `pmih0108_haptics` |
| Battery | works (dual bq27z561) | Stage 2 wired | `i2c5` + `i2c6` |
| Hall / Lid polarity | ADSP SSC hinge/hall (not AP GPIO 209) | Verified via live survey (03:02 CST) | Needs `libssc` / ADSP sensor bridge -> `SW_LID` |
| Suspend | works | not started | |
| Modem | works | not started | |
| Camera | works | not started | |
| Fingerprint | works (side xiaomi-fp) | not started | |
