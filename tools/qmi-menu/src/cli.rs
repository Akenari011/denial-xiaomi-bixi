//! CLI subcommand parser and runner (`status`, `prefs`, `set-mode`, `restore`, `raw`).

use std::time::Duration;

use crate::bands::{bands_to_mask_words, mask_words_to_bands, NrMode, RatPreset};
use crate::dms::BandCapabilities;
use crate::modem::{self, format_prefs, format_snapshot, ModemSession};
use crate::nas::{self, NetworkSelection, PlmnScanRat, SelectionUpdate};
use crate::qmi::{format_raw_response, parse_num_u16, parse_num_u32, parse_tlv_spec, Error};

/// Band selection argument for `set-bands`: keep current, HW default, or explicit list.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BandSpec {
    Keep,
    Default,
    Bands(Vec<u16>),
}

impl BandSpec {
    pub fn parse(s: &str) -> Result<Self, Error> {
        let trimmed = s.trim();
        if trimmed.eq_ignore_ascii_case("keep") {
            return Ok(Self::Keep);
        }
        if trimmed.eq_ignore_ascii_case("default") {
            return Ok(Self::Default);
        }
        if trimmed.is_empty() {
            return Err(Error::InvalidInput("empty band list (use keep, default, or CSV bands)".to_owned()));
        }
        let mut bands = Vec::new();
        for tok in trimmed.split(',') {
            let tok = tok.trim();
            if tok.is_empty() {
                return Err(Error::InvalidInput(format!("empty band entry in '{s}'")));
            }
            let num_s = tok
                .strip_prefix(|c: char| matches!(c, 'b' | 'B' | 'n' | 'N'))
                .unwrap_or(tok);
            let band = num_s.parse::<u16>().map_err(|_| {
                Error::InvalidInput(format!("invalid band '{tok}' (expected 1..=512)"))
            })?;
            if !(1..=512).contains(&band) {
                return Err(Error::InvalidInput(format!(
                    "band {band} out of range (expected 1..=512)"
                )));
            }
            bands.push(band);
        }
        bands.sort_unstable();
        bands.dedup();
        if bands.is_empty() {
            return Err(Error::InvalidInput("band set must not be empty".to_owned()));
        }
        Ok(Self::Bands(bands))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Command {
    Gui,
    Help,
    Version,
    Status,
    Prefs,
    BandCaps {
        json: bool,
    },
    SetBands {
        lte: BandSpec,
        sa: BandSpec,
        nsa: BandSpec,
        permanent: bool,
        prefer_ext: bool,
    },
    PlmnScan {
        rat: PlmnScanRat,
        json: bool,
    },
    PlmnSelect {
        selection: NetworkSelection,
        permanent: bool,
    },
    SetMode {
        preset: RatPreset,
        nr_mode: Option<NrMode>,
        voice_domain: Option<u32>,
        service_domain: Option<u32>,
        usage_setting: Option<u32>,
        permanent: bool,
    },
    Restore {
        permanent: bool,
    },
    LockLte {
        earfcn: u32,
        pci: u16,
    },
    LockNr {
        arfcn: u32,
        pci: Option<u16>,
        scs_khz: u32,
        band: Option<u16>,
    },
    UnlockCell {
        lte: bool,
        nr: bool,
    },
    CellLockStatus,
    Raw {
        service_id: u32,
        msg_id: u16,
        tlvs: Vec<(u8, Vec<u8>)>,
        timeout_ms: u64,
    },
}

pub fn help_text() -> &'static str {
    "bixi-qmi-menu - Native QMI over QRTR debug tool for Denial OS

USAGE:
  bixi-qmi-menu                          Launch touch Wayland GUI
  bixi-qmi-menu --gui                    Launch touch Wayland GUI
  bixi-qmi-menu status [--sim <1|2>]      Show live network status & signal
  bixi-qmi-menu prefs [--sim <1|2>]       Show current System Selection Preferences
  bixi-qmi-menu band-caps [--json]        Show hardware LTE/NR5G band capabilities
  bixi-qmi-menu set-bands <lte|keep|default> <sa|keep|default> <nsa|keep|default> [opts]
      opts: --permanent (persist across reboot; default: until power cycle)
            --prefer-ext (prefer extended LTE TLV 0x24)
  bixi-qmi-menu plmn-scan [--rat auto|nr|lte] [--json]
  bixi-qmi-menu plmn-select <auto|manual> [mcc] [mnc] [--permanent]
  bixi-qmi-menu set-mode <preset> [opts] Set RAT/NR/domain preferences
      presets: auto | nr-only | nr-lte | lte-only
      --nr <sa+nsa|sa|nsa>
      --voice <ps-pref|ps-only|cs-pref|cs-only>
      --domain <cs-ps|ps-only|cs-only>
      --usage <data|voice>
      --permanent                        Persist across reboot (default: power-cycle)
  bixi-qmi-menu restore [--permanent]    Restore Auto RAT and HW default band masks
  bixi-qmi-menu cell-lock-status         Show active LTE/NR5G cell lock state
  bixi-qmi-menu lock-lte <earfcn> <pci>  Lock modem to one LTE cell
  bixi-qmi-menu lock-nr <arfcn> [pci] --scs <15|30|60|120|240> [--band <1..512>]
      (when <pci> is given, --band is required; without <pci>, locks ARFCN+SCS)
  bixi-qmi-menu unlock-cell [lte|nr|all] Clear LTE and/or NR5G cell lock (default: all)
  bixi-qmi-menu raw <svc> <msg> [tlv...] [--timeout-ms N]
      example: bixi-qmi-menu raw 0x03 0x0024
      example: bixi-qmi-menu raw 0x03 0x0033 0x17:00 0x21:02000000
  bixi-qmi-menu -h | --help              Show this help
  bixi-qmi-menu -V | --version           Show version
  Global flag: --sim <1|2> (or env SIM=1|2) selects active SIM slot (default: 1).
"
}

fn parse_voice(s: &str) -> Result<u32, Error> {
    match s.to_ascii_lowercase().as_str() {
        "cs-only" | "cs" => Ok(nas::VOICE_CS_ONLY),
        "ps-only" | "ps" => Ok(nas::VOICE_PS_ONLY),
        "cs-pref" | "cs-preferred" => Ok(nas::VOICE_CS_PREFERRED),
        "ps-pref" | "ps-preferred" => Ok(nas::VOICE_PS_PREFERRED),
        _ => Err(Error::InvalidInput(format!("unknown voice domain '{s}'"))),
    }
}

fn parse_domain(s: &str) -> Result<u32, Error> {
    match s.to_ascii_lowercase().as_str() {
        "cs-only" | "cs" => Ok(nas::SERVICE_DOMAIN_CS_ONLY),
        "ps-only" | "ps" => Ok(nas::SERVICE_DOMAIN_PS_ONLY),
        "cs-ps" | "cs+ps" | "both" => Ok(nas::SERVICE_DOMAIN_CS_PS),
        _ => Err(Error::InvalidInput(format!("unknown service domain '{s}'"))),
    }
}

fn parse_usage(s: &str) -> Result<u32, Error> {
    match s.to_ascii_lowercase().as_str() {
        "data" | "data-centric" => Ok(nas::USAGE_DATA_CENTRIC),
        "voice" | "voice-centric" => Ok(nas::USAGE_VOICE_CENTRIC),
        _ => Err(Error::InvalidInput(format!("unknown usage setting '{s}'"))),
    }
}

pub fn parse_sim_slot(s: &str) -> Result<u8, Error> {
    match s.trim() {
        "1" => Ok(1),
        "2" => Ok(2),
        other => Err(Error::InvalidInput(format!("invalid SIM slot '{other}' (expected 1 or 2)"))),
    }
}

pub fn resolve_sim_slot(cli_slot: Option<u8>) -> Result<u8, Error> {
    if let Some(slot) = cli_slot {
        return match slot {
            1 | 2 => Ok(slot),
            _ => Err(Error::InvalidInput(format!("invalid SIM slot '{slot}' (expected 1 or 2)"))),
        };
    }
    match std::env::var("SIM") {
        Ok(val) if !val.trim().is_empty() => parse_sim_slot(&val),
        _ => Ok(1),
    }
}

fn mask_words_summary<const N: usize>(mask: Option<[u64; N]>) -> String {
    match mask {
        Some(m) => mask_words_to_bands(&m)
            .iter()
            .map(|b| b.to_string())
            .collect::<Vec<_>>()
            .join(","),
        None => "keep".to_owned(),
    }
}

fn resolve_lte_band_spec(spec: &BandSpec, caps: Option<&BandCapabilities>) -> Result<Option<[u64; 4]>, Error> {
    let mask = match spec {
        BandSpec::Keep => return Ok(None),
        BandSpec::Default => caps
            .map(BandCapabilities::lte_ext_mask)
            .ok_or_else(|| Error::InvalidInput("LTE default bands unavailable".to_owned()))?,
        BandSpec::Bands(bands) => {
            let m = bands_to_mask_words::<4>(bands);
            if mask_words_to_bands(&m).len() != bands.len() {
                return Err(Error::InvalidInput(
                    "LTE band numbers above 256 cannot be encoded in LTE mask (max 1..=256)".to_owned(),
                ));
            }
            m
        }
    };
    if mask.iter().all(|&w| w == 0) {
        return Err(Error::InvalidInput(
            "refusing empty (all-zero) LTE band mask that would cause no service".to_owned(),
        ));
    }
    Ok(Some(mask))
}

fn resolve_nr_band_spec(
    spec: &BandSpec,
    label: &str,
    caps: Option<&BandCapabilities>,
) -> Result<Option<[u64; 8]>, Error> {
    let mask = match spec {
        BandSpec::Keep => return Ok(None),
        BandSpec::Default => caps
            .map(BandCapabilities::nr5g_mask)
            .ok_or_else(|| Error::InvalidInput(format!("NR default bands unavailable for {label}")))?,
        BandSpec::Bands(bands) => bands_to_mask_words::<8>(bands),
    };
    if mask.iter().all(|&w| w == 0) {
        return Err(Error::InvalidInput(format!(
            "refusing empty (all-zero) {label} band mask that would cause no service"
        )));
    }
    Ok(Some(mask))
}

/// Build a band-only `SelectionUpdate` from parsed specs and optional HW caps.
pub fn build_band_selection_update(
    lte: &BandSpec,
    sa: &BandSpec,
    nsa: &BandSpec,
    caps: Option<&BandCapabilities>,
    permanent: bool,
) -> Result<SelectionUpdate, Error> {
    if matches!(lte, BandSpec::Default) && caps.map(|c| c.lte_bands.is_empty()).unwrap_or(true) {
        return Err(Error::InvalidInput("hardware default LTE band set is empty".to_owned()));
    }
    let ext_lte_band_pref = resolve_lte_band_spec(lte, caps)?;
    let nr5g_sa_band_pref = resolve_nr_band_spec(sa, "NR-SA", caps)?;
    let nr5g_nsa_band_pref = resolve_nr_band_spec(nsa, "NR-NSA", caps)?;
    if ext_lte_band_pref.is_none() && nr5g_sa_band_pref.is_none() && nr5g_nsa_band_pref.is_none() {
        return Err(Error::InvalidInput(
            "set-bands with all three 'keep' would not change anything".to_owned(),
        ));
    }
    Ok(SelectionUpdate {
        ext_lte_band_pref,
        nr5g_sa_band_pref,
        nr5g_nsa_band_pref,
        permanent,
        ..SelectionUpdate::default()
    })
}

pub fn format_band_caps_text(caps: &BandCapabilities) -> String {
    let mut lte = caps.lte_bands.clone();
    lte.sort_unstable();
    lte.dedup();
    let mut nr = caps.nr5g_bands.clone();
    nr.sort_unstable();
    nr.dedup();
    let join = |v: &[u16]| v.iter().map(|b| b.to_string()).collect::<Vec<_>>().join(",");
    format!("LTE Caps : {}\nNR Caps : {}\n", join(&lte), join(&nr))
}

pub fn format_band_caps_json(caps: &BandCapabilities) -> String {
    let mut lte = caps.lte_bands.clone();
    lte.sort_unstable();
    lte.dedup();
    let mut nr = caps.nr5g_bands.clone();
    nr.sort_unstable();
    nr.dedup();
    let arr = |v: &[u16]| format!("[{}]", v.iter().map(|b| b.to_string()).collect::<Vec<_>>().join(","));
    format!("{{\"ok\":true,\"lte\":{},\"nr\":{}}}\n", arr(&lte), arr(&nr))
}

pub fn parse_args_with_sim(args: &[String]) -> Result<(Command, Option<u8>), Error> {
    let mut filtered = Vec::with_capacity(args.len());
    let mut sim_slot = None;
    let mut i = 0;
    while i < args.len() {
        if args[i] == "--sim" {
            let v = args
                .get(i + 1)
                .ok_or_else(|| Error::InvalidInput("missing --sim value (1 or 2)".to_owned()))?;
            sim_slot = Some(parse_sim_slot(v)?);
            i += 2;
        } else if let Some(v) = args[i].strip_prefix("--sim=") {
            sim_slot = Some(parse_sim_slot(v)?);
            i += 1;
        } else {
            filtered.push(args[i].clone());
            i += 1;
        }
    }
    let cmd = parse_args(&filtered)?;
    Ok((cmd, sim_slot))
}

pub fn parse_args(args: &[String]) -> Result<Command, Error> {
    if args.is_empty() {
        return Ok(Command::Gui);
    }
    match args[0].as_str() {
        "--gui" => Ok(Command::Gui),
        "-h" | "--help" | "help" => Ok(Command::Help),
        "-V" | "--version" => Ok(Command::Version),
        "status" => Ok(Command::Status),
        "prefs" => Ok(Command::Prefs),
        "band-caps" => {
            let mut json = false;
            for a in &args[1..] {
                match a.as_str() {
                    "--json" => json = true,
                    other => return Err(Error::InvalidInput(format!("unknown flag '{other}'"))),
                }
            }
            Ok(Command::BandCaps { json })
        }
        "set-bands" => {
            let mut permanent = false;
            let mut prefer_ext = false;
            let mut pos = Vec::new();
            for a in &args[1..] {
                match a.as_str() {
                    "--permanent" => permanent = true,
                    "--prefer-ext" => prefer_ext = true,
                    other => pos.push(other),
                }
            }
            if pos.len() != 3 {
                return Err(Error::InvalidInput(
                    "set-bands requires <lte_csv|keep|default> <sa_csv|keep|default> <nsa_csv|keep|default>"
                        .to_owned(),
                ));
            }
            Ok(Command::SetBands {
                lte: BandSpec::parse(pos[0])?,
                sa: BandSpec::parse(pos[1])?,
                nsa: BandSpec::parse(pos[2])?,
                permanent,
                prefer_ext,
            })
        }
        "plmn-scan" => {
            let mut rat = PlmnScanRat::Auto;
            let mut rat_set = false;
            let mut json = false;
            let mut i = 1;
            while i < args.len() {
                match args[i].as_str() {
                    "--json" => {
                        json = true;
                        i += 1;
                    }
                    "--rat" => {
                        let v = args.get(i + 1).ok_or_else(|| {
                            Error::InvalidInput("missing --rat value (auto|nr|lte)".to_owned())
                        })?;
                        rat = PlmnScanRat::parse(v).ok_or_else(|| {
                            Error::InvalidInput(format!("unknown --rat '{v}' (use auto|nr|lte)"))
                        })?;
                        rat_set = true;
                        i += 2;
                    }
                    other if !other.starts_with('-') && !rat_set && PlmnScanRat::parse(other).is_some() => {
                        rat = PlmnScanRat::parse(other).unwrap();
                        rat_set = true;
                        i += 1;
                    }
                    other => return Err(Error::InvalidInput(format!("unknown flag '{other}'"))),
                }
            }
            Ok(Command::PlmnScan { rat, json })
        }
        "plmn-select" => {
            let mut permanent = false;
            let mut pos = Vec::new();
            for a in &args[1..] {
                match a.as_str() {
                    "--permanent" => permanent = true,
                    other => pos.push(other),
                }
            }
            let mode = pos.first().ok_or_else(|| {
                Error::InvalidInput("plmn-select requires <auto|manual> [mcc] [mnc]".to_owned())
            })?;
            if pos.len() > 3 {
                return Err(Error::InvalidInput("too many arguments for plmn-select".to_owned()));
            }
            let selection = NetworkSelection::parse(mode, pos.get(1).copied(), pos.get(2).copied())?;
            Ok(Command::PlmnSelect { selection, permanent })
        }
        "cell-lock-status" => Ok(Command::CellLockStatus),
        "lock-lte" => {
            let earfcn_s = args.get(1).ok_or_else(|| Error::InvalidInput("lock-lte requires <earfcn> <pci>".to_owned()))?;
            let pci_s = args.get(2).ok_or_else(|| Error::InvalidInput("lock-lte requires <earfcn> <pci>".to_owned()))?;
            let earfcn = earfcn_s.parse::<u32>().map_err(|_| Error::InvalidInput(format!("invalid EARFCN '{earfcn_s}'")))?;
            let pci = pci_s.parse::<u16>().map_err(|_| Error::InvalidInput(format!("invalid PCI '{pci_s}'")))?;
            if pci > 503 {
                return Err(Error::InvalidInput("LTE PCI must be 0..=503".to_owned()));
            }
            Ok(Command::LockLte { earfcn, pci })
        }
        "lock-nr" => {
            let arfcn_s = args.get(1).ok_or_else(|| Error::InvalidInput("lock-nr requires <arfcn> [pci] --scs <kHz> [--band <n>]".to_owned()))?;
            let arfcn = arfcn_s.parse::<u32>().map_err(|_| Error::InvalidInput(format!("invalid NR ARFCN '{arfcn_s}'")))?;
            let mut i = 2;
            let mut pci = None;
            if let Some(tok) = args.get(i) {
                if !tok.starts_with('-') {
                    let p = tok.parse::<u16>().map_err(|_| Error::InvalidInput(format!("invalid NR PCI '{tok}'")))?;
                    if p > 1007 {
                        return Err(Error::InvalidInput("NR PCI must be 0..=1007".to_owned()));
                    }
                    pci = Some(p);
                    i += 1;
                }
            }
            let mut scs_khz = None;
            let mut band = None;
            while i < args.len() {
                match args[i].as_str() {
                    "--scs" => {
                        let v = args.get(i + 1).ok_or_else(|| Error::InvalidInput("missing --scs value".to_owned()))?;
                        let k = v.parse::<u32>().map_err(|_| Error::InvalidInput(format!("invalid --scs '{v}'")))?;
                        if nas::scs_enum_from_khz(k).is_none() {
                            return Err(Error::InvalidInput("SCS must be one of 15, 30, 60, 120, 240".to_owned()));
                        }
                        scs_khz = Some(k);
                        i += 2;
                    }
                    "--band" => {
                        let v = args.get(i + 1).ok_or_else(|| Error::InvalidInput("missing --band value".to_owned()))?;
                        let stripped = v.strip_prefix('n').or_else(|| v.strip_prefix('N')).unwrap_or(v);
                        let b = stripped.parse::<u16>().map_err(|_| Error::InvalidInput(format!("invalid --band '{v}'")))?;
                        if !(1..=512).contains(&b) {
                            return Err(Error::InvalidInput("NR band must be 1..=512".to_owned()));
                        }
                        band = Some(b);
                        i += 2;
                    }
                    other => return Err(Error::InvalidInput(format!("unknown flag '{other}'"))),
                }
            }
            let scs_khz = scs_khz.ok_or_else(|| Error::InvalidInput("lock-nr requires --scs <15|30|60|120|240>".to_owned()))?;
            if pci.is_some() && band.is_none() {
                return Err(Error::InvalidInput("lock-nr with PCI requires --band <1..512>".to_owned()));
            }
            Ok(Command::LockNr {
                arfcn,
                pci,
                scs_khz,
                band,
            })
        }
        "unlock-cell" => {
            let target = args.get(1).map(|s| s.to_ascii_lowercase()).unwrap_or_else(|| "all".to_owned());
            match target.as_str() {
                "all" => Ok(Command::UnlockCell { lte: true, nr: true }),
                "lte" => Ok(Command::UnlockCell { lte: true, nr: false }),
                "nr" | "nr5g" | "5g" => Ok(Command::UnlockCell { lte: false, nr: true }),
                other => Err(Error::InvalidInput(format!("unknown unlock-cell target '{other}' (use lte|nr|all)"))),
            }
        }
        "restore" => {
            let mut permanent = false;
            for a in &args[1..] {
                match a.as_str() {
                    "--permanent" => permanent = true,
                    other => return Err(Error::InvalidInput(format!("unknown flag '{other}'"))),
                }
            }
            Ok(Command::Restore { permanent })
        }
        "set-mode" => {
            let preset_str = args
                .get(1)
                .ok_or_else(|| Error::InvalidInput("set-mode requires a preset".to_owned()))?;
            let preset = RatPreset::parse(preset_str)
                .ok_or_else(|| Error::InvalidInput(format!("unknown preset '{preset_str}'")))?;
            let mut nr_mode = None;
            let mut voice_domain = None;
            let mut service_domain = None;
            let mut usage_setting = None;
            let mut permanent = false;
            let mut i = 2;
            while i < args.len() {
                match args[i].as_str() {
                    "--nr" => {
                        let v = args.get(i + 1).ok_or_else(|| Error::InvalidInput("missing --nr value".to_owned()))?;
                        nr_mode = Some(NrMode::parse(v).ok_or_else(|| Error::InvalidInput(format!("unknown --nr value '{v}'")))?);
                        i += 2;
                    }
                    "--voice" => {
                        let v = args.get(i + 1).ok_or_else(|| Error::InvalidInput("missing --voice value".to_owned()))?;
                        voice_domain = Some(parse_voice(v)?);
                        i += 2;
                    }
                    "--domain" => {
                        let v = args.get(i + 1).ok_or_else(|| Error::InvalidInput("missing --domain value".to_owned()))?;
                        service_domain = Some(parse_domain(v)?);
                        i += 2;
                    }
                    "--usage" => {
                        let v = args.get(i + 1).ok_or_else(|| Error::InvalidInput("missing --usage value".to_owned()))?;
                        usage_setting = Some(parse_usage(v)?);
                        i += 2;
                    }
                    "--permanent" => {
                        permanent = true;
                        i += 1;
                    }
                    other => return Err(Error::InvalidInput(format!("unknown flag '{other}'"))),
                }
            }
            Ok(Command::SetMode {
                preset,
                nr_mode,
                voice_domain,
                service_domain,
                usage_setting,
                permanent,
            })
        }
        "raw" => {
            let svc_s = args
                .get(1)
                .ok_or_else(|| Error::InvalidInput("raw requires <svc> <msg_id>".to_owned()))?;
            let msg_s = args
                .get(2)
                .ok_or_else(|| Error::InvalidInput("raw requires <msg_id>".to_owned()))?;
            let service_id = parse_num_u32(svc_s)?;
            let msg_id = parse_num_u16(msg_s)?;
            let mut timeout_ms = 5000u64;
            let mut tlv_parts = Vec::new();
            let mut i = 3;
            while i < args.len() {
                if args[i] == "--timeout-ms" {
                    let v = args.get(i + 1).ok_or_else(|| Error::InvalidInput("missing --timeout-ms value".to_owned()))?;
                    timeout_ms = v.parse::<u64>().map_err(|_| Error::InvalidInput(format!("invalid timeout '{v}'")))?;
                    i += 2;
                } else {
                    tlv_parts.push(args[i].as_str());
                    i += 1;
                }
            }
            let tlvs = parse_tlv_spec(&tlv_parts.join(" "))?;
            Ok(Command::Raw {
                service_id,
                msg_id,
                tlvs,
                timeout_ms,
            })
        }
        other => Err(Error::InvalidInput(format!("unknown subcommand '{other}' (try --help)"))),
    }
}

pub fn run_command(cmd: Command) -> Result<(), Error> {
    let sim_slot = resolve_sim_slot(None)?;
    run_command_for_slot(cmd, sim_slot)
}

pub fn run_command_for_slot(cmd: Command, sim_slot: u8) -> Result<(), Error> {
    match cmd {
        Command::Gui => Ok(()),
        Command::Help => {
            print!("{}", help_text());
            Ok(())
        }
        Command::Version => {
            println!("bixi-qmi-menu {}", env!("CARGO_PKG_VERSION"));
            Ok(())
        }
        Command::Status => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            let snap = session.query_snapshot()?;
            print!("{}", format_snapshot(&snap));
            Ok(())
        }
        Command::Prefs => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            let prefs = session.query_prefs()?;
            print!("{}", format_prefs(&prefs));
            Ok(())
        }
        Command::BandCaps { json } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            let caps = session.query_band_caps()?;
            if json {
                print!("{}", format_band_caps_json(&caps));
            } else {
                print!("{}", format_band_caps_text(&caps));
            }
            Ok(())
        }
        Command::SetBands { lte, sa, nsa, permanent, prefer_ext } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            let needs_defaults = matches!(lte, BandSpec::Default)
                || matches!(sa, BandSpec::Default)
                || matches!(nsa, BandSpec::Default);
            let caps = if needs_defaults {
                Some(session.query_band_caps()?)
            } else {
                None
            };
            let update = build_band_selection_update(&lte, &sa, &nsa, caps.as_ref(), permanent)?;
            if prefer_ext {
                session.apply_update_with_prefer_ext(&update, true)?;
            } else {
                session.apply_update(&update)?;
            }

            // Verify read-back: up to 4 polls, 350ms apart.
            let mut last_detail = String::from("no successful query_prefs() reply");
            let mut verified = false;
            for attempt in 0..4 {
                match session.query_prefs() {
                    Ok(actual) => {
                        let mismatches = nas::selection_update_mismatches(&update, &actual);
                        if mismatches.is_empty() {
                            verified = true;
                            break;
                        }
                        last_detail = mismatches.join(", ");
                    }
                    Err(e) => {
                        last_detail = e.to_string();
                    }
                }
                if attempt < 3 {
                    std::thread::sleep(Duration::from_millis(350));
                }
            }
            if !verified {
                return Err(Error::WithContext {
                    context: format!("set-bands read-back not confirmed after 4 polls: {last_detail}"),
                    source: Box::new(Error::Timeout),
                });
            }
            println!(
                "Set Bands verified ({}): LTE={}, SA={}, NSA={}",
                if permanent { "permanent" } else { "until power cycle" },
                mask_words_summary(update.ext_lte_band_pref),
                mask_words_summary(update.nr5g_sa_band_pref),
                mask_words_summary(update.nr5g_nsa_band_pref)
            );
            Ok(())
        }
        Command::PlmnScan { rat, json } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            let items = session.network_scan(rat)?;
            if json {
                print!("{}", nas::format_network_scan_json(&items));
            } else {
                print!("{}", nas::format_network_scan_text(&items));
            }
            Ok(())
        }
        Command::PlmnSelect { selection, permanent } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            session.set_network_selection(&selection, permanent)?;
            match selection {
                NetworkSelection::Auto => {
                    println!(
                        "Network selection set to automatic ({})",
                        if permanent { "permanent" } else { "until power cycle" }
                    );
                }
                NetworkSelection::Manual { mcc, mnc, mnc_len } => {
                    println!(
                        "Network selection set to manual {:03}-{} ({} digit MNC, {})",
                        mcc,
                        if mnc_len == 3 { format!("{mnc:03}") } else { format!("{mnc:02}") },
                        mnc_len,
                        if permanent { "permanent" } else { "until power cycle" }
                    );
                }
            }
            Ok(())
        }
        Command::SetMode {
            preset,
            nr_mode,
            voice_domain,
            service_domain,
            usage_setting,
            permanent,
        } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            let mut update = SelectionUpdate {
                mode_pref: Some(preset.mode_mask()),
                service_domain,
                usage_setting,
                voice_domain,
                permanent,
                ..SelectionUpdate::default()
            };
            if let Some(nr) = nr_mode {
                let caps = session.query_band_caps().unwrap_or_default();
                let full_nr = caps.nr5g_mask();
                match nr {
                    NrMode::SaAndNsa => {
                        update.nr5g_sa_band_pref = Some(full_nr);
                        update.nr5g_nsa_band_pref = Some(full_nr);
                    }
                    NrMode::SaOnly => {
                        update.nr5g_sa_band_pref = Some(full_nr);
                        update.nr5g_nsa_band_pref = Some([0; 8]);
                    }
                    NrMode::NsaOnly => {
                        update.nr5g_sa_band_pref = Some([0; 8]);
                        update.nr5g_nsa_band_pref = Some(full_nr);
                    }
                }
            }
            session.apply_update(&update)?;
            println!(
                "Applied mode: {} ({})",
                preset.label(),
                if permanent { "permanent" } else { "until power cycle" }
            );
            Ok(())
        }
        Command::Restore { permanent } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            let caps = session.restore_defaults(permanent)?;
            println!(
                "Restored Auto RAT and hardware defaults ({} LTE, {} NR5G bands, {})",
                caps.lte_bands.len(),
                caps.nr5g_bands.len(),
                if permanent { "permanent" } else { "until power cycle" }
            );
            Ok(())
        }
        Command::CellLockStatus => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            match session.query_lte_cell_lock() {
                Ok(lte) if lte.entries.is_empty() => println!("LTE Cell Lock : unlocked"),
                Ok(lte) => {
                    println!("LTE Cell Lock : {} cell(s)", lte.entries.len());
                    for e in lte.entries {
                        println!("  EARFCN={} (u16)  PCI={}", e.earfcn, e.pci);
                    }
                }
                Err(e) => println!("LTE Cell Lock : error ({e})"),
            }
            match session.query_nr_cell_lock() {
                Ok(nr) => {
                    println!("NR Cell Lock  : {}", nas::nr_cell_lock_type_name(nr.lock_type));
                    if let Some(p) = nr.pci {
                        println!(
                            "  ARFCN={}  PCI={}  SCS={} kHz  Bands={:?}",
                            p.arfcn,
                            p.pci,
                            p.scs_khz.map_or("?".into(), |v| v.to_string()),
                            p.bands
                        );
                    }
                    for a in nr.arfcns {
                        println!(
                            "  ARFCN={}  SCS={} kHz",
                            a.arfcn,
                            a.scs_khz.map_or("?".into(), |v| v.to_string())
                        );
                    }
                }
                Err(e) => println!("NR Cell Lock  : error ({e})"),
            }
            Ok(())
        }
        Command::LockLte { earfcn, pci } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            session.lock_lte_cell(earfcn, pci)?;
            println!("Locked LTE cell: EARFCN={earfcn} PCI={pci}");
            Ok(())
        }
        Command::LockNr { arfcn, pci, scs_khz, band } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            if let (Some(p), Some(b)) = (pci, band) {
                session.lock_nr_cell_pci(arfcn, p, scs_khz, b)?;
                println!("Locked NR cell: ARFCN={arfcn} PCI={p} SCS={scs_khz}kHz Band=n{b}");
            } else {
                session.lock_nr_cell_arfcn(arfcn, scs_khz)?;
                println!("Locked NR frequency: ARFCN={arfcn} SCS={scs_khz}kHz");
            }
            Ok(())
        }
        Command::UnlockCell { lte, nr } => {
            let session = ModemSession::connect_for_slot(sim_slot)?;
            if lte {
                session.clear_lte_cell_lock()?;
                println!("LTE cell lock cleared.");
            }
            if nr {
                let sent = session.clear_nr_cell_lock()?;
                if sent {
                    println!("NR cell lock cleared.");
                } else {
                    println!("NR cell lock was already clear.");
                }
            }
            Ok(())
        }
        Command::Raw {
            service_id,
            msg_id,
            tlvs,
            timeout_ms,
        } => {
            let reply = modem::send_raw(service_id, msg_id, tlvs, Duration::from_millis(timeout_ms))?;
            print!("{}", format_raw_response(service_id, &reply));
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parses_band_spec_and_rejects_invalid_sets() {
        assert_eq!(BandSpec::parse("keep").unwrap(), BandSpec::Keep);
        assert_eq!(BandSpec::parse("Default").unwrap(), BandSpec::Default);
        assert_eq!(BandSpec::parse("1,3,5").unwrap(), BandSpec::Bands(vec![1, 3, 5]));
        assert_eq!(
            BandSpec::parse("n78, b1, 28,3,1").unwrap(),
            BandSpec::Bands(vec![1, 3, 28, 78])
        );
        assert_eq!(BandSpec::parse("512").unwrap(), BandSpec::Bands(vec![512]));
        for bad in ["", "0", "513", "-1", "1,,3", "1,", ",1", "abc", "n0"] {
            assert!(BandSpec::parse(bad).is_err(), "should reject '{bad}'");
        }
    }

    #[test]
    fn builds_band_selection_update_and_checks_prefer_ext_tlv() {
        let caps = BandCapabilities {
            legacy_mask: 0,
            lte_mask_64: 0,
            lte_bands: vec![1, 3, 66, 78],
            nr5g_bands: vec![1, 28, 41, 78],
        };
        let update = build_band_selection_update(
            &BandSpec::Default,
            &BandSpec::Bands(vec![78, 1]),
            &BandSpec::Keep,
            Some(&caps),
            true,
        )
        .unwrap();
        let expected_lte = bands_to_mask_words::<4>(&[1, 3, 66, 78]);
        let expected_sa = bands_to_mask_words::<8>(&[1, 78]);
        assert_eq!(update.ext_lte_band_pref, Some(expected_lte));
        assert_eq!(update.nr5g_sa_band_pref, Some(expected_sa));
        assert_eq!(update.nr5g_nsa_band_pref, None);
        assert!(update.permanent);
        assert_eq!(update.change_duration_byte(), nas::CHANGE_PERMANENT);

        let low_only = build_band_selection_update(
            &BandSpec::Bands(vec![1, 3, 5]),
            &BandSpec::Keep,
            &BandSpec::Keep,
            None,
            false,
        )
        .unwrap();
        let legacy_steps = low_only.to_incremental_messages_mode(false);
        assert_eq!(legacy_steps.len(), 1);
        assert!(legacy_steps[0].1.tlv(0x15).is_some());
        assert!(legacy_steps[0].1.tlv(0x24).is_none());
        let ext_steps = low_only.to_incremental_messages_mode(true);
        assert!(ext_steps[0].1.tlv(0x24).is_some());
        assert!(ext_steps[0].1.tlv(0x15).is_none());

        // All-zero or unrepresentable masks are rejected.
        assert!(build_band_selection_update(
            &BandSpec::Keep, &BandSpec::Keep, &BandSpec::Keep, None, false
        ).is_err());
        assert!(build_band_selection_update(
            &BandSpec::Bands(vec![300]), &BandSpec::Keep, &BandSpec::Keep, None, false
        ).is_err(), "LTE >256 cannot silently become zero mask");
        assert!(build_band_selection_update(
            &BandSpec::Default, &BandSpec::Keep, &BandSpec::Keep,
            Some(&BandCapabilities::default()), false
        ).is_err(), "empty hardware default LTE must be rejected");
        let full_nr = build_band_selection_update(
            &BandSpec::Keep, &BandSpec::Default, &BandSpec::Default, Some(&caps), false
        ).unwrap();
        assert_eq!(full_nr.nr5g_sa_band_pref, Some(caps.nr5g_mask()));
        assert_eq!(full_nr.nr5g_nsa_band_pref, Some(caps.nr5g_mask()));
    }

    #[test]
    fn formats_band_caps_lines_and_json() {
        let caps = BandCapabilities {
            legacy_mask: 0,
            lte_mask_64: 0,
            lte_bands: vec![5, 1, 3, 3],
            nr5g_bands: vec![78, 1, 28, 41],
        };
        assert_eq!(format_band_caps_text(&caps), "LTE Caps : 1,3,5\nNR Caps : 1,28,41,78\n");
        assert_eq!(
            format_band_caps_json(&caps),
            "{\"ok\":true,\"lte\":[1,3,5],\"nr\":[1,28,41,78]}\n"
        );
    }

    #[test]
    fn parses_new_cli_subcommands_and_flags() {
        assert_eq!(parse_args(&s(&["band-caps"])).unwrap(), Command::BandCaps { json: false });
        assert_eq!(parse_args(&s(&["band-caps", "--json"])).unwrap(), Command::BandCaps { json: true });
        assert!(parse_args(&s(&["band-caps", "--bogus"])).is_err());

        assert_eq!(
            parse_args(&s(&["set-bands", "1,3", "keep", "default", "--permanent", "--prefer-ext"])).unwrap(),
            Command::SetBands {
                lte: BandSpec::Bands(vec![1, 3]),
                sa: BandSpec::Keep,
                nsa: BandSpec::Default,
                permanent: true,
                prefer_ext: true,
            }
        );
        assert_eq!(
            parse_args_with_sim(&s(&["set-bands", "keep", "1", "28", "--sim", "2"])).unwrap(),
            (Command::SetBands {
                lte: BandSpec::Keep,
                sa: BandSpec::Bands(vec![1]),
                nsa: BandSpec::Bands(vec![28]),
                permanent: false,
                prefer_ext: false,
            }, Some(2))
        );
        assert!(parse_args(&s(&["set-bands", "1,3", "keep"])).is_err());
        assert!(parse_args(&s(&["set-bands", "1,0", "keep", "keep"])).is_err());
        assert!(parse_args(&s(&["set-bands", "keep", "keep", "keep", "--bad"])).is_err());

        assert_eq!(
            parse_args(&s(&["plmn-scan"])).unwrap(),
            Command::PlmnScan { rat: PlmnScanRat::Auto, json: false }
        );
        assert_eq!(
            parse_args(&s(&["plmn-scan", "--rat", "nr", "--json"])).unwrap(),
            Command::PlmnScan { rat: PlmnScanRat::Nr, json: true }
        );
        assert_eq!(
            parse_args(&s(&["plmn-scan", "--rat", "lte"])).unwrap(),
            Command::PlmnScan { rat: PlmnScanRat::Lte, json: false }
        );
        assert!(parse_args(&s(&["plmn-scan", "--rat", "gsm"])).is_err());
        assert!(parse_args(&s(&["plmn-scan", "--rat"])).is_err());

        assert_eq!(
            parse_args(&s(&["plmn-select", "auto"])).unwrap(),
            Command::PlmnSelect { selection: NetworkSelection::Auto, permanent: false }
        );
        assert_eq!(
            parse_args(&s(&["plmn-select", "manual", "460", "00", "--permanent"])).unwrap(),
            Command::PlmnSelect {
                selection: NetworkSelection::Manual { mcc: 460, mnc: 0, mnc_len: 2 },
                permanent: true,
            }
        );
        assert_eq!(
            parse_args_with_sim(&s(&["plmn-select", "manual", "310", "410", "--sim=2"])).unwrap(),
            (Command::PlmnSelect {
                selection: NetworkSelection::Manual { mcc: 310, mnc: 410, mnc_len: 3 },
                permanent: false,
            }, Some(2))
        );
        assert!(parse_args(&s(&["plmn-select"])).is_err());
        assert!(parse_args(&s(&["plmn-select", "auto", "460", "00"])).is_err());
        assert!(parse_args(&s(&["plmn-select", "manual", "460"])).is_err());
        assert!(parse_args(&s(&["plmn-select", "manual", "46", "00"])).is_err());
        assert!(parse_args(&s(&["plmn-select", "manual", "460", "00", "extra"])).is_err());
    }


    fn s(items: &[&str]) -> Vec<String> {
        items.iter().map(|v| (*v).to_owned()).collect()
    }

    #[test]
    fn parses_all_subcommands() {
        assert_eq!(parse_args(&[]).unwrap(), Command::Gui);
        assert_eq!(parse_args(&s(&["status"])).unwrap(), Command::Status);
        assert_eq!(parse_args(&s(&["prefs"])).unwrap(), Command::Prefs);
        assert_eq!(parse_args(&s(&["restore"])).unwrap(), Command::Restore { permanent: false });
        assert_eq!(parse_args(&s(&["restore", "--permanent"])).unwrap(), Command::Restore { permanent: true });
        assert_eq!(
            parse_args(&s(&["set-mode", "nr-lte", "--nr", "sa", "--voice", "ps-pref", "--domain", "cs-ps", "--usage", "data"])).unwrap(),
            Command::SetMode {
                preset: RatPreset::NrLte,
                nr_mode: Some(NrMode::SaOnly),
                voice_domain: Some(nas::VOICE_PS_PREFERRED),
                service_domain: Some(nas::SERVICE_DOMAIN_CS_PS),
                usage_setting: Some(nas::USAGE_DATA_CENTRIC),
                permanent: false,
            }
        );
        assert_eq!(
            parse_args(&s(&["raw", "0x03", "0x0033", "0x17:00", "--timeout-ms", "2000"])).unwrap(),
            Command::Raw {
                service_id: 3,
                msg_id: 0x0033,
                tlvs: vec![(0x17, vec![0])],
                timeout_ms: 2000,
            }
        );
        assert!(parse_args(&s(&["bogus"])).is_err());
        assert!(parse_args(&s(&["set-mode"])).is_err());
        assert!(parse_args(&s(&["raw", "0x03"])).is_err());
        assert_eq!(parse_args(&s(&["cell-lock-status"])).unwrap(), Command::CellLockStatus);
        assert_eq!(
            parse_args(&s(&["lock-lte", "1650", "321"])).unwrap(),
            Command::LockLte { earfcn: 1650, pci: 321 }
        );
        assert!(parse_args(&s(&["lock-lte", "1650", "504"])).is_err());
        assert_eq!(
            parse_args(&s(&["lock-nr", "633984", "444", "--scs", "30", "--band", "n78"])).unwrap(),
            Command::LockNr { arfcn: 633984, pci: Some(444), scs_khz: 30, band: Some(78) }
        );
        assert_eq!(
            parse_args(&s(&["lock-nr", "633984", "--scs", "30"])).unwrap(),
            Command::LockNr { arfcn: 633984, pci: None, scs_khz: 30, band: None }
        );
        assert!(parse_args(&s(&["lock-nr", "633984", "444", "--scs", "30"])).is_err());
        assert!(parse_args(&s(&["lock-nr", "633984", "--scs", "25"])).is_err());
        assert_eq!(parse_args(&s(&["unlock-cell"])).unwrap(), Command::UnlockCell { lte: true, nr: true });
        assert_eq!(parse_args(&s(&["unlock-cell", "lte"])).unwrap(), Command::UnlockCell { lte: true, nr: false });
        assert_eq!(parse_args(&s(&["unlock-cell", "nr"])).unwrap(), Command::UnlockCell { lte: false, nr: true });
        assert!(parse_args(&s(&["unlock-cell", "gsm"])).is_err());

        assert_eq!(parse_args_with_sim(&s(&["status", "--sim", "2"])).unwrap(), (Command::Status, Some(2)));
        assert_eq!(parse_args_with_sim(&s(&["--sim", "1", "prefs"])).unwrap(), (Command::Prefs, Some(1)));
        assert_eq!(parse_args_with_sim(&s(&["status", "--sim=2"])).unwrap(), (Command::Status, Some(2)));
        assert!(parse_args_with_sim(&s(&["status", "--sim", "3"])).is_err());
        assert!(parse_args_with_sim(&s(&["status", "--sim"])).is_err());
    }
}
