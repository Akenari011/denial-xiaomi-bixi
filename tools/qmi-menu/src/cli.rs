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
  bixi-qmi-menu status                   Show live network status & signal
  bixi-qmi-menu prefs                    Show current System Selection Preferences
  bixi-qmi-menu set-mode <preset> [opts] Set RAT/NR/domain preferences
      presets: auto | nr-only | nr-lte | lte-only
      --nr <sa+nsa|sa|nsa>
      --voice <ps-pref|ps-only|cs-pref|cs-only>
      --domain <cs-ps|ps-only|cs-only>
      --usage <data|voice>
      --permanent                        Persist across reboot (default: power-cycle)
  bixi-qmi-menu restore [--permanent]    Restore Auto RAT and HW default band masks
  bixi-qmi-menu raw <svc> <msg> [tlv...] [--timeout-ms N]
      example: bixi-qmi-menu raw 0x03 0x0024
      example: bixi-qmi-menu raw 0x03 0x0033 0x17:00 0x21:02000000
  bixi-qmi-menu -h | --help              Show this help
  bixi-qmi-menu -V | --version           Show version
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
            let session = ModemSession::connect()?;
            let snap = session.query_snapshot()?;
            print!("{}", format_snapshot(&snap));
            Ok(())
        }
        Command::Prefs => {
            let session = ModemSession::connect()?;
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
            let session = ModemSession::connect()?;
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
            let session = ModemSession::connect()?;
            let caps = session.restore_defaults(permanent)?;
            println!(
                "Restored Auto RAT and hardware defaults ({} LTE, {} NR5G bands, {})",
                caps.lte_bands.len(),
                caps.nr5g_bands.len(),
                if permanent { "permanent" } else { "until power cycle" }
            );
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
    }
}
