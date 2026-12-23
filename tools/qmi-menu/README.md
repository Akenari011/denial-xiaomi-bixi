# bixi-qmi-menu

Standalone pure-Rust QMI over QRTR debug tool and native Wayland touch GUI for Denial OS (Arch Linux ARM), inspired by [qcom-band-menu](https://github.com/Fronsipswu/qcom-band-menu).

## Features

- **Pure-Rust QRTR + QMI protocol layer** (no `libqrtr` C library; supports unprivileged `AF_QIPCRTR=42` ephemeral ports):
  - `QMI_CTL (0x00)`: Allocate CID (`0x0022`) / Release CID (`0x0023`) + QMUX envelope codec
  - `DMS (0x02)`: Get Band Capabilities (`0x0045`), Get Operating Mode (`0x002D`)
  - `NAS (0x03)`: Serving System (`0x0024`), System Info (`0x004D` distinguishing NR5G serving, NSA offered, DCNR restricted/unknown), RF Band Info (`0x0031` with multi-carrier CA summary & per-carrier BW pairing), optional LTE Cphy CA Info (`0x00AC` PCell/SCell states), NR/LTE ARFCN List (`0x00D2` NR-CA serving frequencies, RRC state, NR neighbor ARFCNs), read-only `WDS (0x01)` runtime settings & channel rates (`0x002D` / `0x0023`), Signal Info (`0x004F`), Cell Location Info (`0x0043`), Get/Set System Selection Preference (`0x0034` / `0x0033` with exact libqmi TLV IDs and `change_duration` `0x17` defaulting to `0x00` power-cycle safe mode)
  - Generic Raw QMI request / hex TLV parser and response decoder
- **Touch GUI** (`eframe`/`egui` Wayland + glow, dark theme, large buttons, Chinese default with auto-detected system CJK font and `EN/中文` toggle, automatic English fallback when no CJK font is installed):
  - `Live` (`实时`): Serving cell, PLMN, NR5G/DCNR status, active carriers & CA summary (`0x0031` + optional `0x00AC`), RSRP/RSRQ/SNR, cell location, auto-refresh, save diagnostic report to `~/qmi_diag.txt`
  - `RAT/NR`: Auto / NR5G Only / NR5G+LTE / LTE Only, SA+NSA / SA / NSA, Voice Domain, Service Domain, Usage Setting, power-cycle safe default
  - `Bands`: Read hardware capabilities, LTE / NR-SA / NR-NSA toggle grids, Apply & Restore Hardware Defaults
  - `Raw QMI`: Custom service/msg/TLV sender with decoded TLV inspector
- **CLI subcommands** (no GUI started when arguments are passed):
  - `bixi-qmi-menu status`
  - `bixi-qmi-menu prefs`
  - `bixi-qmi-menu set-mode <auto|nr-only|nr-lte|lte-only> [--nr sa+nsa|sa|nsa] [--voice ps-pref|ps-only|cs-pref|cs-only] [--domain cs-ps|ps-only|cs-only] [--usage data|voice] [--permanent]`
  - `bixi-qmi-menu restore [--permanent]`
  - `bixi-qmi-menu cell-lock-status`
  - `bixi-qmi-menu lock-lte <earfcn> <pci>`
  - `bixi-qmi-menu lock-nr <arfcn> [pci] --scs <15|30|60|120|240> [--band <1..512>]`
  - `bixi-qmi-menu unlock-cell [lte|nr|all]`
  - `bixi-qmi-menu raw <svc> <msg> [tlv...] [--timeout-ms N]`

## Desktop Entry

Install `packaging/bixi-qmi-menu.desktop` to `/usr/share/applications/` and the binary to `/usr/bin/bixi-qmi-menu`.
