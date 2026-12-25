//! CLI subcommand parser and runner (`status`, `prefs`, `set-mode`, `restore`, `raw`).

use std::time::Duration;

use crate::bands::{NrMode, RatPreset};
use crate::modem::{self, format_prefs, format_snapshot, ModemSession};
use crate::nas::{self, SelectionUpdate};
use crate::qmi::{format_raw_response, parse_num_u16, parse_num_u32, parse_tlv_spec, Error};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Command {
    Gui,
    Help,
    Version,
    Status,
    Prefs,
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
