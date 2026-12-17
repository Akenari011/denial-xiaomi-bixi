# Xiaomi MIX Flip 2 (bixi)

Hardware survey and port record following the `linux-perpetua` `add-device` procedure.

## Device

- Codename: `bixi`
- Product: Xiaomi MIX Flip 2
- SoC, and its upstream dtsi: Qualcomm SM8750 (Sun / Snapdragon 8 Elite), `arch/arm64/boot/dts/qcom/sm8750.dtsi`
- SoC vendor: `qcom`

## Recovery

- How to reach the bootloader: `Volume Down + Power` (fastboot); EDL via Qualcomm 9008 cable (note: current setup has **no PC**, so **slot `_b` must remain untouched**).
- Slot that stays stock: **slot `_b`** (currently running stock HyperOS with SukiSU root).
- Experimental slot (for future Denial bring-up, once a fastboot recovery path is available): **slot `_a`** (must pass A/B completeness audit first).
- Partitions of the boot chain, with backup path, size and SHA-256:

| Partition | Size | SHA-256 | Blank? | Backup |
| --- | --- | --- | --- | --- |
| `boot_a` / `boot_b` | TBD (96 MiB expected) | TBD | TBD | Local `private-backups/` |
| `init_boot_a` / `init_boot_b` | TBD (8 MiB expected) | TBD | TBD | Local `private-backups/` |
| `vendor_boot_a` / `vendor_boot_b` | TBD (96 MiB expected) | TBD | TBD | Local `private-backups/` |
| `dtbo_a` / `dtbo_b` | TBD | TBD | TBD | Local `private-backups/` |
| `vbmeta_a` / `vbmeta_b` | TBD | TBD | TBD | Local `private-backups/` |
| `vbmeta_system_a` / `vbmeta_system_b` | TBD | TBD | TBD | Local `private-backups/` |

## Boot chain

- Stock images examined (path, SHA-256): TBD (pending Stage 0 dump)
- Header version; which image carries the kernel, which the ramdisks: Android boot header v4 (4096-byte pages); `boot` carries the kernel (`Image`), `init_boot` + `vendor_boot` carry ramdisks & DTB.
- Where the bootloader takes the device tree from: `vendor_boot` + `dtbo` (`bixi-sm8750-overlay.dtbo`)
- AVB: Enabled (bootloader unlocked)
- `devices/boot` adapter: `android-gki`

## Bootloader tree

- Captured or reconstructed; from which boot or partitions, path, SHA-256: TBD (pending `/sys/firmware/fdt` capture from rooted slot `_b`)
- Root compatible: TBD (MiCode overlay lists `qcom,sun-mtp`, `qcom,sun`, etc.; verify real FDT)
- Model: TBD
- Boot argument words that name the device: TBD (`/proc/cmdline`, `/proc/bootconfig`)
- Kernel physical range (`/proc/iomem`): TBD

## Reference kernel

- Tree and exact base: [MiCode/Xiaomi_Kernel_OpenSource `bixi-v-oss`](https://github.com/MiCode/Xiaomi_Kernel_OpenSource/tree/bixi-v-oss) (Linux `6.6.56`, tag `LA.VENDOR.15.4.0.r1-10100-r1.0.r1_00025.1`) + [`MiCode/kernel_devicetree`](https://github.com/MiCode/kernel_devicetree/tree/bixi-v-oss) + [`MiCode/vendor_qcom_opensource_display-devicetree`](https://github.com/MiCode/vendor_qcom_opensource_display-devicetree/tree/bixi-v-oss)
- Hardware facts verified from reference DTS:
  - Inner panel (`DSI-0`): `dsi_o8_42_02_0a_prim_dsc_cmd`, 1224x2912, 4-lane command mode + DSC, 10-bit, Synaptics `S3910P` (`synaptics,tcm-spi` on `qupv3_se2_spi`)
  - Outer cover panel (`DSI-1`): `dsi_o8_42_02_0a_sec_dsc_cmd`, 1208x1392, 2-lane command mode + DSC, 10-bit, Goodix Berlin D (`goodix,brl-d` on `qupv3_se10_spi`), VCI `L8B` (`pm_humu_l8`)
  - USB-C: `dwc3_0` capped at `high-speed` (USB 2.0 only); `&sde_dp` and `&usb_qmp_dp_phy` are `disabled` (no USB-C DisplayPort video out)
  - Battery & Charging: Dual-cell `bq27z561` (3900 + 1265 mAh), Xiaomi MCA (`sc8541` x2 + `sc96281` wireless)
  - Fingerprint: Side-mounted `xiaomi,xiaomi-fp` (`O8_n1_141`, GPIO 85 IRQ / GPIO 111 RST)
  - Lid / Hall sensor: `hall-int2` (GPIO 209) + `hallstate_smp2p_out` (pending real input event trace)

## Device tree nodes left out in step 1

| Node | Needs |
| --- | --- |
| `dsi_o8_42_02_0a_prim_dsc_cmd` & `sec` | Mainline DRM panel drivers + `deniald` clamshell/flip display policy |
| `xiaomi_fp` / MITEE | Userspace TEE bridge (not yet supported in Phonewave) |
| MCA charging (`sc8541`, `sc96281`) | Replaced initially by mainline `qcom_battmgr` + `bq27xxx` |

## Features

| Feature | Reference kernel | This kernel | Item |
| --- | --- | --- | --- |
| Display (Inner) | works | not started | |
| Display (Cover) | works | not started | |
| Touch (Inner / Cover) | works | not started | |
| Storage | works | not started | |
| USB (Device / Host) | works (USB 2.0 HS only) | not started | |
| USB-C Video Out | none (hardware disabled) | none | |
| Wi-Fi | works | not started | |
| Bluetooth | works | not started | |
| Audio | works | not started | |
| Charging | works | not started | |
| Battery | works | not started | |
| Sensors & Hall/Lid | works | not started | |
| Suspend | works | not started | |
| Modem | works | not started | |
| Camera | works | not started | |
| Fingerprint | works | not started | |
