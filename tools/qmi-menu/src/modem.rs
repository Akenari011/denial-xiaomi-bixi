//! High-level QRTR+QMI modem session, diagnostic snapshot, and report formatting.

use std::path::PathBuf;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::bands::{format_band_list, rat_mode, RatPreset};
use crate::diag::DiagState;
use crate::dms::{self, BandCapabilities, ModemDeviceInfo};
use crate::nas::{
    self, ArfcnList, CellLocationInfo, LteCaInfo, Nr5gState, RfBandEntry, SelectionPreferences,
    SelectionUpdate, ServingSystem, SignalInfo, SystemInfo, Technology,
};
use crate::qmi::{service, Client, Error, Message};
use crate::qmi::ERR_NO_NETWORK_FOUND;
use crate::sysinfo::{self, HostSystemInfo};
use crate::wds::{self, WdsSessionInfo};

const LOOKUP_TIMEOUT: Duration = Duration::from_secs(3);
const CELL_LOC_RETRY_DELAY: Duration = Duration::from_millis(120);

/// Resolved serving-cell identifiers combining 0x0043 with fallbacks from
/// 0x0031 (RF band channel), 0x00D2 (NR ARFCN list), 0x004D (SysInfo), and 0x0024 (Serving).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CellDisplaySummary {
    pub pci: Option<u16>,
    pub arfcn: Option<u32>,
    pub tac: Option<u32>,
    pub cell_id: Option<u64>,
    pub from_fallback: bool,
}

/// Unified carrier row fusing 0x0031 (RF bands), 0x00AC (LTE CA), and 0x00D2 (NR serving ARFCNs).
#[derive(Clone, Debug, PartialEq)]
pub struct CarrierRow {
    pub role: String,
    pub rat: String,
    pub band: String,
    pub bandwidth: Option<String>,
    pub arfcn: Option<u32>,
    pub freq_mhz: Option<f64>,
    pub pci: Option<u16>,
    pub state: Option<String>,
}

fn short_rat_label(radio: u8) -> &'static str {
    match radio {
        nas::RADIO_5GNR => "NR",
        nas::RADIO_LTE => "LTE",
        other => nas::radio_name(other),
    }
}

fn strip_rat_prefix(s: &str) -> &str {
    s.strip_prefix("NR ")
        .or_else(|| s.strip_prefix("LTE "))
        .or_else(|| s.strip_prefix("WCDMA "))
        .or_else(|| s.strip_prefix("GSM "))
        .unwrap_or(s)
}

/// Complete live network diagnostic snapshot.
#[derive(Clone, Debug)]
pub struct NetworkSnapshot {
    pub sim_slot: u8,
    pub timestamp_unix: u64,
    pub host_info: HostSystemInfo,
    pub device_info: Option<ModemDeviceInfo>,
    pub operating_mode: Option<u8>,
    pub serving: ServingSystem,
    pub system_info: Option<SystemInfo>,
    pub rf_bands: Vec<RfBandEntry>,
    pub lte_ca_info: Option<LteCaInfo>,
    pub arfcn_list: Option<ArfcnList>,
    pub wds_info: Option<WdsSessionInfo>,
    pub diag_state: Option<DiagState>,
    pub signal: Option<SignalInfo>,
    pub cell_location: Option<CellLocationInfo>,
    /// NAS PHY Channel Info (0x0148): idle-state PCI / bandwidth fallback.
    pub phy_channel: Option<nas::PhyChannelInfo>,
    pub prefs: Option<SelectionPreferences>,
    pub warnings: Vec<String>,
}

impl NetworkSnapshot {
    pub fn effective_tech(&self) -> (Technology, Nr5gState) {
        match &self.system_info {
            Some(si) => si.effective_nr5g(&self.serving),
            None => {
                let t = self.serving.technology();
                let nr = match t {
                    Technology::G5 => Nr5gState::Serving,
                    Technology::G4 => Nr5gState::Unknown,
                    _ => Nr5gState::NotOffered,
                };
                (t, nr)
            }
        }
    }

    pub fn effective_cell_summary(&self) -> CellDisplaySummary {
        let mut out = CellDisplaySummary::default();
        let mut used_fallback = false;
        if let Some(ref cl) = self.cell_location {
            if let Some(ref nr) = cl.nr5g {
                out.pci = Some(nr.pci);
                out.arfcn = nr.arfcn.or(cl.nr5g_arfcn);
                out.tac = Some(nr.tac);
                out.cell_id = Some(nr.global_cell_id);
            } else if let Some(ref l) = cl.lte {
                out.pci = Some(l.pci);
                out.arfcn = Some(l.earfcn);
                out.tac = Some(u32::from(l.tac));
                out.cell_id = Some(u64::from(l.global_cell_id));
            } else if let Some(a) = cl.nr5g_arfcn {
                out.arfcn = Some(a);
            }
        }

        // Fallback PCI: 0x0148 PHY Channel Info still answers in 5G SA RRC Idle,
        // where 0x0043 Cell Location Info returns NoNetworkFound.
        if out.pci.is_none() {
            let fb = self.phy_channel.as_ref().and_then(|p| p.pci);
            if fb.is_some() {
                out.pci = fb;
                used_fallback = true;
            }
        }

        // Fallback ARFCN: 0x00D2 serving list, then 0x0031 active primary carrier channel.
        if out.arfcn.is_none() {
            let fb = self
                .arfcn_list
                .as_ref()
                .and_then(|a| a.nr_serving.as_ref())
                .and_then(|v| v.first().copied())
                .or_else(|| self.rf_bands.first().map(|b| b.channel));
            if fb.is_some() {
                out.arfcn = fb;
                used_fallback = true;
            }
        }

        // Fallback TAC: 0x004D SysInfo (NR5G preferred), then 0x0024 Serving LTE TAC.
        if out.tac.is_none() {
            let fb = self
                .system_info
                .as_ref()
                .and_then(|si| {
                    si.nr5g_sys
                        .as_ref()
                        .and_then(|n| n.tac)
                        .or_else(|| si.lte_sys.as_ref().and_then(|l| l.tac))
                })
                .or_else(|| self.serving.lte_tac.map(u32::from));
            if fb.is_some() {
                out.tac = fb;
                used_fallback = true;
            }
        }

        // Fallback Cell ID: 0x004D SysInfo (NR5G preferred), then 0x0024 Serving Cell ID.
        if out.cell_id.is_none() {
            let fb = self
                .system_info
                .as_ref()
                .and_then(|si| {
                    si.nr5g_sys
                        .as_ref()
                        .and_then(|n| n.cell_id)
                        .or_else(|| si.lte_sys.as_ref().and_then(|l| l.cell_id))
                })
                .map(u64::from)
                .or_else(|| self.serving.cell_id.map(u64::from));
            if fb.is_some() {
                out.cell_id = fb;
                used_fallback = true;
            }
        }

        out.from_fallback = used_fallback;
        out
    }

    /// Deduplicated list of all active/serving carriers (`PCC`, `SCC1`, `SCC2`, ...)
    /// combining `0x0031` (RF Band Info), `0x00AC` (LTE CA Info), and `0x00D2` (NR serving ARFCNs).
    pub fn effective_carriers(&self) -> Vec<CarrierRow> {
        let cell_sum = self.effective_cell_summary();
        // PCC PCI fallback from 0x0148 when 0x0043 did not provide one.
        let phy_pci = self.phy_channel.as_ref().and_then(|p| p.pci);
        let mut rows: Vec<CarrierRow> = Vec::new();

        // 1) RF Band Info (0x0031): primary + secondary entries with bandwidth when available.
        for (idx, b) in self.rf_bands.iter().enumerate() {
            let rat = short_rat_label(b.radio).to_owned();
            let band = strip_rat_prefix(&b.band_name).to_owned();
            let bandwidth = b
                .bandwidth
                .map(|bw| strip_rat_prefix(crate::bands::dl_bandwidth_name(bw)).to_owned());
            let freq_mhz = if b.radio == nas::RADIO_5GNR {
                nas::nr_arfcn_to_mhz(b.channel)
            } else {
                None
            };
            let pci = if idx == 0 {
                if b.radio == nas::RADIO_5GNR {
                    self.cell_location.as_ref().and_then(|c| c.nr5g.as_ref()).map(|n| n.pci).or(cell_sum.pci).or(phy_pci)
                } else if b.radio == nas::RADIO_LTE {
                    self.cell_location.as_ref().and_then(|c| c.lte.as_ref()).map(|l| l.pci).or(cell_sum.pci).or(phy_pci)
                } else {
                    None
                }
            } else {
                None
            };
            rows.push(CarrierRow {
                role: String::new(),
                rat,
                band,
                bandwidth,
                arfcn: Some(b.channel),
                freq_mhz,
                pci,
                state: None,
            });
        }

        // 2) LTE Cphy CA Info (0x00AC): enrich matching LTE carriers or append missing ones.
        if let Some(ref ca) = self.lte_ca_info {
            if let Some(ref p) = ca.pcell {
                let p_ch = u32::from(p.rx_channel);
                let bw = strip_rat_prefix(p.bandwidth_name()).to_owned();
                if let Some(existing) = rows.iter_mut().find(|r| r.rat == "LTE" && r.arfcn == Some(p_ch)) {
                    if existing.pci.is_none() {
                        existing.pci = Some(p.pci);
                    }
                    if existing.bandwidth.is_none() && bw != "-" {
                        existing.bandwidth = Some(bw);
                    }
                } else {
                    rows.push(CarrierRow {
                        role: String::new(),
                        rat: "LTE".to_owned(),
                        band: strip_rat_prefix(&p.band_name).to_owned(),
                        bandwidth: (bw != "-").then_some(bw),
                        arfcn: Some(p_ch),
                        freq_mhz: None,
                        pci: Some(p.pci),
                        state: None,
                    });
                }
            }
            for sc in &ca.scells {
                let sc_ch = u32::from(sc.rx_channel);
                let bw = strip_rat_prefix(sc.bandwidth_name()).to_owned();
                let st = nas::scell_state_name(sc.state).to_owned();
                if let Some(existing) = rows.iter_mut().find(|r| r.rat == "LTE" && r.arfcn == Some(sc_ch)) {
                    if existing.pci.is_none() {
                        existing.pci = Some(sc.pci);
                    }
                    if existing.bandwidth.is_none() && bw != "-" {
                        existing.bandwidth = Some(bw);
                    }
                    existing.state = Some(st);
                } else {
                    rows.push(CarrierRow {
                        role: String::new(),
                        rat: "LTE".to_owned(),
                        band: strip_rat_prefix(&sc.band_name).to_owned(),
                        bandwidth: (bw != "-").then_some(bw),
                        arfcn: Some(sc_ch),
                        freq_mhz: None,
                        pci: Some(sc.pci),
                        state: Some(st),
                    });
                }
            }
        }

        // 3) NR Serving ARFCN list (0x00D2 TLV 0x1C): append any NR-CA carriers absent from 0x0031.
        if let Some(srv) = self.arfcn_list.as_ref().and_then(|a| a.nr_serving.as_ref()) {
            for &arfcn in srv {
                if let Some(existing) = rows.iter_mut().find(|r| r.rat == "NR" && r.arfcn == Some(arfcn)) {
                    if existing.freq_mhz.is_none() {
                        existing.freq_mhz = nas::nr_arfcn_to_mhz(arfcn);
                    }
                    continue;
                }
                let freq_mhz = nas::nr_arfcn_to_mhz(arfcn);
                let band = freq_mhz.map(nas::infer_nr_band).unwrap_or("NR").to_owned();
                let is_pcc = rows.is_empty();
                rows.push(CarrierRow {
                    role: String::new(),
                    rat: "NR".to_owned(),
                    band,
                    bandwidth: None,
                    arfcn: Some(arfcn),
                    freq_mhz,
                    pci: if is_pcc { cell_sum.pci.or(phy_pci) } else { None },
                    state: None,
                });
            }
        }

        for (idx, r) in rows.iter_mut().enumerate() {
            r.role = if idx == 0 {
                "PCC".to_owned()
            } else {
                format!("SCC{idx}")
            };
        }
        rows
    }
}

pub fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

pub fn diag_default_path() -> PathBuf {
    if let Ok(home) = std::env::var("HOME") {
        PathBuf::from(home).join("qmi_diag.txt")
    } else {
        PathBuf::from("qmi_diag.txt")
    }
}

/// Format a pure-ASCII diagnostic report suitable for terminal output and `~/qmi_diag.txt`.
pub fn format_snapshot(snap: &NetworkSnapshot) -> String {
    let (shown_tech, nr_state) = snap.effective_tech();
    let mut s = String::new();
    s.push_str("=== BIXI QMI DIAGNOSTIC REPORT ===\n");
    s.push_str(&format!("Active SIM Slot : SIM {}\n", snap.sim_slot));
    s.push_str(&format!("Timestamp (unix): {}\n", snap.timestamp_unix));
    if let Some(m) = snap.operating_mode {
        s.push_str(&format!("Modem Mode      : {} ({m})\n", dms::operating_mode_name(m)));
    }
    s.push_str("\n--- Host Kernel & Modem Drivers ---\n");
    s.push_str(&format!(
        "  Kernel          : {}\n",
        snap.host_info.kernel_release.as_deref().unwrap_or("N/A")
    ));
    for m in &snap.host_info.modules {
        s.push_str(&format!("  {:<15} : {}\n", m.name, m.summary()));
    }
    if let Some(ref di) = snap.device_info {
        if !di.is_empty() {
            s.push_str("\n--- Modem Firmware (DMS) ---\n");
            if let Some(ref v) = di.manufacturer { s.push_str(&format!("  Manufacturer    : {v}\n")); }
            if let Some(ref v) = di.model { s.push_str(&format!("  Model           : {v}\n")); }
            if let Some(ref v) = di.revision { s.push_str(&format!("  Revision        : {v}\n")); }
            if let Some(ref v) = di.hw_revision { s.push_str(&format!("  HW Revision     : {v}\n")); }
            if let Some(ref v) = di.sw_version { s.push_str(&format!("  SW Version      : {v}\n")); }
        }
    }
    s.push_str("\n--- Serving Network ---\n");
    s.push_str(&format!(
        "Registration    : {} ({})  CS={}  PS={}  Roaming={}\n",
        nas::registration_name(snap.serving.registration),
        snap.serving.registration,
        nas::attach_name(snap.serving.cs_attach),
        nas::attach_name(snap.serving.ps_attach),
        match snap.serving.roaming {
            Some(true) => "Yes",
            Some(false) => "No",
            None => "Unknown",
        }
    ));
    if let (Some(mcc), Some(mnc)) = (snap.serving.mcc, snap.serving.mnc) {
        let name = snap.serving.operator_name.as_deref().unwrap_or("-");
        s.push_str(&format!("PLMN            : {mcc:03}-{mnc:02} ({name})\n"));
    }
    s.push_str(&format!(
        "Technology      : {} (radios: {})\n",
        shown_tech.as_str(),
        nas::radio_names(&snap.serving.radios)
    ));
    s.push_str(&format!("NR5G / DCNR     : {}\n", nr_state.detail()));
    if snap.serving.lac.is_some() || snap.serving.cell_id.is_some() || snap.serving.lte_tac.is_some() {
        s.push_str(&format!(
            "Serving IDs     : LAC={}  CID={}  LTE_TAC={}\n",
            snap.serving.lac.map_or("-".into(), |v| v.to_string()),
            snap.serving.cell_id.map_or("-".into(), |v| format!("{v:#x}")),
            snap.serving.lte_tac.map_or("-".into(), |v| v.to_string()),
        ));
    }
    if let Some(si) = &snap.system_info {
        s.push_str(&format!(
            "System Info     : nr5g_avail={:?} dcnr_restricted={:?} sim_reject={}\n",
            si.nr5g_avail,
            si.dcnr_restricted,
            nas::sim_reject_name(si.sim_reject_state)
        ));
        if let Some(ref l) = si.lte_sys {
            s.push_str(&format!(
                "  SysInfo LTE   : status={}  domain={}  TAC={}  CID={}\n",
                l.service_status.map_or("-".into(), |v| nas::nas_service_status_name(v).to_owned()),
                l.domain.map_or("-".into(), |v| nas::nas_service_domain_name(v).to_owned()),
                l.tac.map_or("-".into(), |v| v.to_string()),
                l.cell_id.map_or("-".into(), |v| format!("{v:#x}")),
            ));
        }
        if let Some(ref n) = si.nr5g_sys {
            s.push_str(&format!(
                "  SysInfo NR5G  : status={}  domain={}  TAC={}  CID={}\n",
                n.service_status.map_or("-".into(), |v| nas::nas_service_status_name(v).to_owned()),
                n.domain.map_or("-".into(), |v| nas::nas_service_domain_name(v).to_owned()),
                n.tac.map_or("-".into(), |v| v.to_string()),
                n.cell_id.map_or("-".into(), |v| format!("{v:#x}")),
            ));
        }
    }

    s.push_str("\n--- Active RF Bands (0x0031) ---\n");
    let ca_summary = nas::summarize_carriers(&snap.rf_bands);
    s.push_str(&format!("  Summary         : {}\n", ca_summary.format_en()));
    if snap.rf_bands.is_empty() {
        s.push_str("  (none reported)\n");
    } else {
        for (idx, b) in snap.rf_bands.iter().enumerate() {
            let role = if idx == 0 {
                "PCC".to_owned()
            } else {
                format!("SCC{idx}")
            };
            s.push_str(&format!(
                "  [{role:<4}] {}  {} (enum {})  CH={}  BW={}\n",
                nas::radio_name(b.radio),
                b.band_name,
                b.band_enum,
                b.channel,
                b.bandwidth_name()
            ));
        }
    }
    let eff_carriers = snap.effective_carriers();
    if eff_carriers.len() > snap.rf_bands.len() {
        s.push_str("\n--- Effective Carriers (0x0031/0x00AC/0x00D2) ---\n");
        for c in &eff_carriers {
            let freq = c.freq_mhz.map_or(String::new(), |f| format!("  {f:.2} MHz"));
            let pci = c.pci.map_or(String::new(), |p| format!("  PCI={p}"));
            let bw = c.bandwidth.as_deref().unwrap_or("-");
            let ch = c.arfcn.map_or("-".into(), |a| a.to_string());
            s.push_str(&format!(
                "  [{:<4}] {} {}  CH={ch}{freq}  BW={bw}{pci}\n",
                c.role, c.rat, c.band
            ));
        }
    }
    if let Some(ca) = &snap.lte_ca_info {
        if !ca.is_empty() {
            s.push_str("\n--- LTE Cphy CA Info (0x00AC) ---\n");
            if let Some(p) = &ca.pcell {
                s.push_str(&format!(
                    "  [PCell ] {} (enum {})  PCI={}  CH={}  BW={}\n",
                    p.band_name,
                    p.band_enum,
                    p.pci,
                    p.rx_channel,
                    p.bandwidth_name()
                ));
            } else if let Some(bw) = ca.dl_bandwidth {
                s.push_str(&format!(
                    "  PCell DL BW     : {}\n",
                    crate::bands::dl_bandwidth_name(bw)
                ));
            }
            for sc in &ca.scells {
                s.push_str(&format!(
                    "  [SCell{}] {} (enum {})  PCI={}  CH={}  BW={}  State={}\n",
                    sc.index,
                    sc.band_name,
                    sc.band_enum,
                    sc.pci,
                    sc.rx_channel,
                    sc.bandwidth_name(),
                    nas::scell_state_name(sc.state)
                ));
            }
        }
    }

    if let Some(ar) = &snap.arfcn_list {
        if !ar.is_empty() {
            s.push_str("\n--- NR ARFCN List (0x00D2) ---\n");
            if let Some(rrc) = ar.nr_rrc {
                s.push_str(&format!("  NR RRC          : {} ({rrc})\n", nas::nr_rrc_state_name(rrc)));
            }
            if let Some(rrc) = ar.lte_rrc {
                s.push_str(&format!("  LTE RRC         : {} ({rrc})\n", nas::lte_rrc_state_name(rrc)));
            }
            if let Some(ref srv) = ar.nr_serving {
                if srv.len() >= 2 {
                    s.push_str(&format!("  NR-CA           : {} carriers\n", srv.len()));
                }
                let joined = srv.iter().map(|a| a.to_string()).collect::<Vec<_>>().join(", ");
                s.push_str(&format!("  NR Serving      : {joined}\n"));
            }
            if let Some(ref nb) = ar.nr_neighbor {
                let joined = if nb.is_empty() {
                    "none".to_owned()
                } else {
                    nb.iter().map(|a| a.to_string()).collect::<Vec<_>>().join(", ")
                };
                s.push_str(&format!("  NR Neighbors    : {joined}\n"));
            }
        }
    }

    if let Some(w) = &snap.wds_info {
        s.push_str("\n--- WDS Session, Rates & QoS (0x002D / 0x0023 / 0x0044 / 0x002B / QoS 0x04) ---\n");
        if w.bound || !w.bound_ip_families.is_empty() {
            let fams: Vec<String> = w.bound_ip_families.iter().map(|f| wds::ip_family_name(*f).to_owned()).collect();
            let fam_str = if fams.is_empty() { "-".to_owned() } else { fams.join(",") };
            s.push_str(&format!(
                "  WDS Binding     : bound={}  families={fam_str}\n",
                w.bound
            ));
        }
        if let Some(ref apn) = w.apn {
            s.push_str(&format!("  APN             : {apn}\n"));
        }
        if let Some((pt, pi)) = w.profile_id {
            let pname = w.profile_name.as_deref().unwrap_or("-");
            s.push_str(&format!("  Profile         : {} #{pi} ({pname})\n", wds::profile_type_name(pt)));
        }
        if let Some(pdp) = w.pdp_type {
            s.push_str(&format!("  PDP Type        : {}\n", wds::pdp_type_name(pdp)));
        }
        if let Some(ref db) = w.data_bearer {
            s.push_str(&format!("  Data Bearer     : {}\n", db.describe()));
        } else if let Some(et) = w.ext_tech {
            s.push_str(&format!("  Ext Tech        : {}\n", wds::ext_tech_name(et)));
        }
        if let Some(ip4) = w.ipv4_addr {
            let pref = w.ipv4_prefix.map_or(String::new(), |p| format!("/{p}"));
            s.push_str(&format!("  IPv4            : {ip4}{pref}\n"));
        }
        if let Some((ip6, pref)) = w.ipv6_addr {
            s.push_str(&format!("  IPv6            : {ip6}/{pref}\n"));
        }
        if let Some(mtu) = w.mtu {
            s.push_str(&format!("  MTU             : {mtu}\n"));
        }
        if let Some(ref r) = w.channel_rates {
            let src = if r.extended { "0x10" } else { "0x01" };
            s.push_str(&format!(
                "  Air Max({src})    : DL={}  UL={}  (air-interface HW peak)\n",
                wds::format_bps(r.max_rx_bps),
                wds::format_bps(r.max_tx_bps)
            ));
            s.push_str(&format!(
                "  Air Cur({src})    : DL={}  UL={}\n",
                wds::format_bps(r.rx_bps),
                wds::format_bps(r.tx_bps)
            ));
        }
        if let Some(ref q) = w.granted_qos {
            s.push_str(&format!(
                "  Granted QoS     : Max DL={} UL={}  GBR DL={} UL={} ({})\n",
                wds::format_bps(u64::from(q.max_dl_bps)),
                wds::format_bps(u64::from(q.max_ul_bps)),
                wds::format_bps(u64::from(q.guaranteed_dl_bps)),
                wds::format_bps(u64::from(q.guaranteed_ul_bps)),
                wds::traffic_class_name(q.traffic_class),
            ));
        }
        if let Some(ref prof) = w.active_profile {
            if let Some((vstart, vend)) = prof.vlan_range {
                s.push_str(&format!("  Profile VLAN    : {vstart}-{vend}\n"));
            }
            if let Some(ref lq) = prof.lte_qos {
                s.push_str(&format!(
                    "  LTE QoS (0x2E)  : {}  MBR DL={} UL={}  GBR DL={} UL={}\n",
                    wds::format_qci(lq.qci),
                    wds::format_bps(u64::from(lq.max_dl_bps)),
                    wds::format_bps(u64::from(lq.max_ul_bps)),
                    wds::format_bps(u64::from(lq.guaranteed_dl_bps)),
                    wds::format_bps(u64::from(lq.guaranteed_ul_bps)),
                ));
            } else {
                s.push_str("  QCI (Profile)   : N/A\n");
            }
            if let Some(ref uq) = prof.umts_qos {
                s.push_str(&format!(
                    "  Profile QoS(17) : Max DL={} UL={}  GBR DL={} UL={} ({})\n",
                    wds::format_bps(u64::from(uq.max_dl_bps)),
                    wds::format_bps(u64::from(uq.max_ul_bps)),
                    wds::format_bps(u64::from(uq.guaranteed_dl_bps)),
                    wds::format_bps(u64::from(uq.guaranteed_ul_bps)),
                    wds::traffic_class_name(uq.traffic_class),
                ));
            }
        } else {
            s.push_str("  QCI (Profile)   : N/A\n");
        }
        if w.qos_supported.is_some() || w.qos_bound || w.qos_bind_subscription.is_some() {
            let sup = match w.qos_supported {
                Some(true) => "Supported",
                Some(false) => "Not Supported",
                None => "Unknown",
            };
            let sub = w.qos_bind_subscription.map_or("-".to_owned(), |v| v.to_string());
            s.push_str(&format!(
                "  QoS Svc (0x04)  : {sup}  bound={}  sub={sub}\n",
                w.qos_bound
            ));
        }
        if let Some(ref ds) = snap.diag_state {
            if let Some(ref cap) = ds.last_capture {
                s.push_str(&format!(
                    "  Carrier AMBR    : {}  ({} ts={})\n",
                    cap.format_ambr().unwrap_or_else(|| "N/A".to_owned()),
                    cap.source,
                    cap.timestamp_unix,
                ));
                s.push_str(&format!(
                    "  Live 5QI / QCI  : {}\n",
                    cap.format_qos_id().unwrap_or_else(|| "N/A".to_owned()),
                ));
                s.push_str(&format!("  DIAG Capture    : {}\n", cap.summary));
            } else {
                let msg = if ds.enabled { "Waiting for DIAG OTA" } else { "N/A (DIAG off)" };
                s.push_str(&format!("  Carrier AMBR    : {msg}\n"));
                s.push_str(&format!("  Live 5QI / QCI  : {msg}\n"));
            }
            if !ds.nr_neighbors.is_empty() {
                let items: Vec<String> = ds
                    .nr_neighbors
                    .iter()
                    .map(|c| {
                        let role = if c.is_serving { "S" } else { "N" };
                        let rsrp = c
                            .rsrp_dbm()
                            .map_or("-".to_owned(), |v| format!("{v:.1}dBm"));
                        let rsrq = c
                            .rsrq_db()
                            .map_or("-".to_owned(), |v| format!("{v:.1}dB"));
                        format!("[{role}]PCI={}/CH={}/{rsrp}/{rsrq}", c.pci, c.arfcn)
                    })
                    .collect();
                s.push_str(&format!("  NR Meas (0xB97F): {}\n", items.join(", ")));
            }
            if let Some(ref note) = ds.nr_meas_note {
                s.push_str(&format!("  NR Meas Note    : {note}\n"));
            }
            s.push_str(&format!("  DIAG Status     : {}\n", ds.status));
        } else {
            s.push_str("  Carrier AMBR    : N/A (DIAG off)\n");
            s.push_str("  Live 5QI / QCI  : N/A (DIAG off)\n");
        }
        if let Some(ref note) = w.note {
            s.push_str(&format!("  Note            : {note}\n"));
        }
        if !w.diagnostics.is_empty() {
            s.push_str("  Probe Trace     :\n");
            for line in &w.diagnostics {
                s.push_str(&format!("    {line}\n"));
            }
        }
    }

    s.push_str("\n--- Signal ---\n");
    match &snap.signal {
        Some(sig) => {
            if let Some(p) = sig.percent() {
                s.push_str(&format!("  Strength        : {p}%\n"));
            }
            if sig.nr_rsrp_dbm.is_some() || sig.nr_rsrq_db.is_some() || sig.nr_snr_db.is_some() {
                s.push_str(&format!(
                    "  NR5G            : RSRP={}  RSRQ={}  SNR={}\n",
                    sig.nr_rsrp_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                    sig.nr_rsrq_db.map_or("-".into(), |v| format!("{v} dB")),
                    sig.nr_snr_db.map_or("-".into(), |v| format!("{v:.1} dB")),
                ));
            }
            if sig.lte_rsrp_dbm.is_some() || sig.lte_rsrq_db.is_some() || sig.lte_snr_db.is_some() {
                s.push_str(&format!(
                    "  LTE             : RSRP={}  RSRQ={}  SNR={}  RSSI={}\n",
                    sig.lte_rsrp_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                    sig.lte_rsrq_db.map_or("-".into(), |v| format!("{v} dB")),
                    sig.lte_snr_db.map_or("-".into(), |v| format!("{v:.1} dB")),
                    sig.lte_rssi_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                ));
            }
            if sig.wcdma_rssi_dbm.is_some() || sig.wcdma_rscp_dbm.is_some() {
                s.push_str(&format!(
                    "  WCDMA           : RSSI={}  RSCP={}  ECIO={}\n",
                    sig.wcdma_rssi_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                    sig.wcdma_rscp_dbm.map_or("-".into(), |v| format!("{v} dBm")),
                    sig.wcdma_ecio_db.map_or("-".into(), |v| format!("{v:.1} dB")),
                ));
            }
            if let Some(g) = sig.gsm_rssi_dbm {
                s.push_str(&format!("  GSM             : RSSI={g} dBm\n"));
            }
        }
        None => s.push_str("  (unavailable)\n"),
    }

    s.push_str("\n--- Cell Location ---\n");
    match &snap.cell_location {
        Some(cl) => {
            if let Some(nr) = &cl.nr5g {
                s.push_str(&format!(
                    "  NR5G Cell       : PLMN={}-{}  TAC={}  GCI={:#x}  PCI={}  ARFCN={}  RSRP={:.1} dBm  RSRQ={:.1} dB  SNR={:.1} dB\n",
                    nr.mcc,
                    nr.mnc,
                    nr.tac,
                    nr.global_cell_id,
                    nr.pci,
                    nr.arfcn.map_or("-".into(), |a| a.to_string()),
                    nr.rsrp_dbm(),
                    nr.rsrq_db(),
                    nr.snr_db()
                ));
            } else if let Some(arfcn) = cl.nr5g_arfcn {
                s.push_str(&format!("  NR5G ARFCN      : {arfcn}\n"));
            }
            if let Some(lte) = &cl.lte {
                s.push_str(&format!(
                    "  LTE Cell        : PLMN={}-{}  TAC={}  GCI={:#x}  EARFCN={}  PCI={}  Idle={}  IntraNeighbors={}\n",
                    lte.mcc, lte.mnc, lte.tac, lte.global_cell_id, lte.earfcn, lte.pci, lte.idle, lte.neighbors.len()
                ));
                for nb in &lte.neighbors {
                    s.push_str(&format!(
                        "    [LTE Intra] EARFCN={}  PCI={:<3}  RSRP={:.1} dBm  RSRQ={:.1} dB  RSSI={:.1} dBm\n",
                        lte.earfcn, nb.pci, nb.rsrp_dbm(), nb.rsrq_db(), nb.rssi_dbm()
                    ));
                }
            }
            for grp in &cl.lte_inter_freq {
                for nb in &grp.cells {
                    s.push_str(&format!(
                        "    [LTE Inter] EARFCN={}  PCI={:<3}  RSRP={:.1} dBm  RSRQ={:.1} dB  RSSI={:.1} dBm\n",
                        grp.earfcn, nb.pci, nb.rsrp_dbm(), nb.rsrq_db(), nb.rssi_dbm()
                    ));
                }
            }
            for nb in &cl.lte_neighbor_wcdma {
                s.push_str(&format!(
                    "    [LTE->WCDMA] UARFCN={}  PSC={:<3}  RSCP={:.1} dBm  EcNo={:.1} dB\n",
                    nb.uarfcn, nb.psc, nb.rscp_dbm(), nb.ecio_db()
                ));
            }
            for nb in &cl.lte_neighbor_gsm {
                s.push_str(&format!(
                    "    [LTE->GSM] ARFCN={}  BSIC={:#04x}  RSSI={:.1} dBm\n",
                    nb.arfcn, nb.bsic, nb.rssi_dbm()
                ));
            }
            if let Some(ta) = cl.lte_timing_advance {
                s.push_str(&format!("  LTE TA          : {ta}\n"));
            }
            if !cl.raw_tlvs.is_empty() {
                s.push_str(&format!("  CellLoc TLVs    : {}\n", cl.raw_tlvs));
            }
            if let Some(u) = &cl.umts {
                s.push_str(&format!(
                    "  UMTS Cell       : PLMN={}-{}  LAC={}  CID={}  UARFCN={}  PSC={}  RSCP={}  ECIO={}\n",
                    u.mcc, u.mnc, u.lac, u.cell_id, u.uarfcn, u.psc, u.rscp, u.ecio
                ));
            }
            if let Some(g) = &cl.geran {
                s.push_str(&format!(
                    "  GERAN Cell      : PLMN={}-{}  LAC={}  CID={}  ARFCN={}  BSIC={}  RX={}\n",
                    g.mcc, g.mnc, g.lac, g.cell_id, g.arfcn, g.bsic, g.rx_level
                ));
            }
        }
        None => {
            let fb = snap.effective_cell_summary();
            if fb.arfcn.is_some() || fb.tac.is_some() || fb.cell_id.is_some() || fb.pci.is_some() {
                s.push_str(&format!(
                    "  Cell Fallback   : ARFCN={}  TAC={}  CID={}  PCI={} (from 0x0031/0x004D/0x0024/0x0148)\n",
                    fb.arfcn.map_or("-".into(), |a| a.to_string()),
                    fb.tac.map_or("-".into(), |t| t.to_string()),
                    fb.cell_id.map_or("-".into(), |c| format!("{c:#x}")),
                    fb.pci.map_or("-".into(), |p| p.to_string()),
                ));
            } else {
                s.push_str("  (unavailable)\n");
            }
        }
    }

    s.push_str("\n--- PHY Channel (0x0148) ---\n");
    match &snap.phy_channel {
        Some(p) => {
            let radio = p
                .radio
                .map_or("-".to_owned(), |r| format!("{} ({r})", nas::radio_name(r)));
            let pci = p.pci.map_or("-".to_owned(), |v| v.to_string());
            let bw = p.bw_code.map_or("-".to_owned(), |b| {
                format!("{} (enum {b})", crate::bands::dl_bandwidth_name(b))
            });
            let extra = p.extra_u16.map_or("-".to_owned(), |v| v.to_string());
            s.push_str(&format!(
                "  Summary         : RAT={radio}  PCI={pci}  BW={bw}  extra_u16={extra}\n"
            ));
        }
        None => s.push_str("  Summary         : (unavailable)\n"),
    }

    if let Some(p) = &snap.prefs {
        s.push_str("\n--- System Selection Preferences ---\n");
        s.push_str(&format_prefs(p));
    }

    if !snap.warnings.is_empty() {
        s.push_str("\n--- Warnings ---\n");
        for w in &snap.warnings {
            s.push_str(&format!("  ! {w}\n"));
        }
    }
    s
}

pub fn format_prefs(p: &SelectionPreferences) -> String {
    let mut s = String::new();
    s.push_str(&format!(
        "  Mode Pref       : {} ({})\n",
        p.mode_description(),
        p.mode_pref.map_or("-".into(), |m| format!("{m:#06x}"))
    ));
    if let Some(dm) = p.disabled_modes {
        s.push_str(&format!("  Disabled Modes  : {} ({dm:#06x})\n", rat_mode::describe(dm)));
    }
    s.push_str(&format!("  NR Mode         : {}\n", p.nr_mode_description()));
    s.push_str(&format!("  Service Domain  : {}\n", nas::service_domain_name(p.service_domain)));
    s.push_str(&format!("  Usage Setting   : {}\n", nas::usage_name(p.usage_setting)));
    s.push_str(&format!("  Voice Domain    : {}\n", nas::voice_domain_name(p.voice_domain)));
    s.push_str(&format!("  LTE Bands       : {}\n", format_band_list("B", &p.lte_bands())));
    s.push_str(&format!("  NR5G SA Bands   : {}\n", format_band_list("n", &p.nr5g_sa_bands())));
    s.push_str(&format!("  NR5G NSA Bands  : {}\n", format_band_list("n", &p.nr5g_nsa_bands())));
    if let Some(bp) = p.band_pref {
        s.push_str(&format!("  Legacy BandMask : {bp:#018x}\n"));
    }
    s
}

/// Live QRTR connection holding DMS and NAS service clients.
pub struct ModemSession {
    sim_slot: u8,
    nas: Client,
    dms: Option<Client>,
    bind_warnings: Vec<String>,
}

impl ModemSession {
    pub fn connect() -> Result<Self, Error> {
        Self::connect_for_slot(1)
    }

    /// Connect NAS & DMS clients bound to SIM slot `1` (primary) or `2` (secondary).
    /// Gracefully records a warning instead of failing if subscription binding is unsupported.
    pub fn connect_for_slot(slot: u8) -> Result<Self, Error> {
        if slot != 1 && slot != 2 {
            return Err(Error::InvalidInput(format!("SIM slot must be 1 or 2, got {slot}")));
        }
        let nas = Client::connect(service::NAS, LOOKUP_TIMEOUT)?;
        let dms = Client::connect(service::DMS, LOOKUP_TIMEOUT).ok();
        let mut bind_warnings = Vec::new();
        if let Err(e) = nas::bind_subscription_for_slot(&nas, slot) {
            bind_warnings.push(format!("NAS bind SIM {slot} (0x0045): {e}"));
        }
        if let Some(ref d) = dms {
            if let Err(e) = dms::bind_subscription_for_slot(d, slot) {
                bind_warnings.push(format!("DMS bind SIM {slot} (0x0054): {e}"));
            }
        }
        Ok(Self {
            sim_slot: slot,
            nas,
            dms,
            bind_warnings,
        })
    }

    pub fn sim_slot(&self) -> u8 {
        self.sim_slot
    }

    /// Switch active SIM slot by re-opening and re-binding NAS/DMS clients for the new slot.
    pub fn set_sim_slot(&mut self, slot: u8) -> Result<(), Error> {
        let next = Self::connect_for_slot(slot)?;
        *self = next;
        Ok(())
    }

    pub fn query_snapshot(&self) -> Result<NetworkSnapshot, Error> {
        let mut warnings = self.bind_warnings.clone();
        let host_info = sysinfo::collect_host_info();
        let (operating_mode, device_info) = match &self.dms {
            Some(d) => {
                let mode = match dms::get_operating_mode(d) {
                    Ok(m) => m,
                    Err(e) => {
                        warnings.push(format!("DMS operating mode: {e}"));
                        None
                    }
                };
                let (di, dw) = dms::get_device_info(d);
                warnings.extend(dw);
                (mode, Some(di))
            }
            None => {
                warnings.push("DMS service unavailable".to_owned());
                (None, None)
            }
        };

        let serving = nas::get_serving_system(&self.nas)?;
        let system_info = match nas::get_system_info(&self.nas) {
            Ok(si) => Some(si),
            Err(e) => {
                warnings.push(format!("NAS system info: {e}"));
                None
            }
        };
        let rf_bands = match nas::get_rf_band_info(&self.nas) {
            Ok(b) => b,
            Err(e) => {
                warnings.push(format!("NAS RF band info: {e}"));
                Vec::new()
            }
        };
        let lte_ca_info = match nas::get_lte_cphy_ca_info(&self.nas) {
            Ok(ca) => ca,
            Err(e) => {
                warnings.push(format!("NAS LTE CA info: {e}"));
                None
            }
        };
        let arfcn_list = match nas::get_arfcn_list(&self.nas) {
            Ok(list) => list,
            Err(e) => {
                warnings.push(format!("NAS ARFCN list: {e}"));
                None
            }
        };
        let wds_info = Some(wds::query_wds_info_for_slot(self.sim_slot));
        let signal = match nas::get_signal_info(&self.nas) {
            Ok(sig) => sig,
            Err(e) => {
                warnings.push(format!("NAS signal info: {e}"));
                None
            }
        };
        let cell_location = match query_cell_location_with_retry(&self.nas, serving.registration == 1) {
            Ok(cl) => cl,
            Err(e) => {
                warnings.push(format!("NAS cell location: {e}"));
                None
            }
        };
        let phy_channel = match nas::get_phy_channel_info(&self.nas) {
            Ok(p) => p,
            Err(e) => {
                warnings.push(format!("NAS PHY channel info (0x0148): {e}"));
                None
            }
        };
        let prefs = match nas::get_selection_preferences(&self.nas) {
            Ok(p) => Some(p),
            Err(e) => {
                warnings.push(format!("NAS selection prefs: {e}"));
                None
            }
        };

        Ok(NetworkSnapshot {
            sim_slot: self.sim_slot,
            timestamp_unix: unix_now(),
            host_info,
            device_info,
            operating_mode,
            serving,
            system_info,
            rf_bands,
            lte_ca_info,
            arfcn_list,
            wds_info,
            diag_state: None,
            signal,
            cell_location,
            phy_channel,
            prefs,
            warnings,
        })
    }

    pub fn query_band_caps(&self) -> Result<BandCapabilities, Error> {
        let dms = match &self.dms {
            Some(d) => d,
            None => return Err(Error::ServiceNotFound(service::DMS)),
        };
        dms::get_band_capabilities(dms)
    }

    pub fn query_prefs(&self) -> Result<SelectionPreferences, Error> {
        nas::get_selection_preferences(&self.nas)
    }

    pub fn apply_update(&self, update: &SelectionUpdate) -> Result<(), Error> {
        self.apply_update_with_prefer_ext(update, false)
    }

    /// Like `apply_update`, but `prefer_ext_lte` forces extended LTE TLV 0x24
    /// even when all selected bands fit in 1..=64 (with legacy fallback).
    pub fn apply_update_with_prefer_ext(
        &self,
        update: &SelectionUpdate,
        prefer_ext_lte: bool,
    ) -> Result<(), Error> {
        let prefer_ext_lte = prefer_ext_lte || if update.ext_lte_band_pref.is_some() {
            nas::get_selection_preferences(&self.nas)
                .map(|p| p.ext_lte_band_pref.is_some())
                .unwrap_or(false)
                || self
                    .query_band_caps()
                    .map(|c| c.lte_bands.iter().any(|&b| b > 64))
                    .unwrap_or(false)
        } else {
            false
        };
        nas::set_selection_preferences_ext(&self.nas, update, prefer_ext_lte)
    }

    pub fn network_scan(&self, rat: nas::PlmnScanRat) -> Result<Vec<nas::ScannedPlmn>, Error> {
        nas::network_scan(&self.nas, rat)
    }

    pub fn set_network_selection(
        &self,
        selection: &nas::NetworkSelection,
        permanent: bool,
    ) -> Result<(), Error> {
        nas::set_network_selection(&self.nas, selection, permanent)
    }

    pub fn query_lte_cell_lock(&self) -> Result<nas::LteCellLockState, Error> {
        nas::get_lte_cell_lock(&self.nas)
    }

    pub fn query_nr_cell_lock(&self) -> Result<nas::NrCellLockState, Error> {
        nas::get_nr_cell_lock(&self.nas)
    }

    pub fn lock_lte_cell(&self, earfcn: u32, pci: u16) -> Result<(), Error> {
        nas::set_lte_cell_lock(&self.nas, earfcn, pci)
    }

    pub fn clear_lte_cell_lock(&self) -> Result<(), Error> {
        nas::clear_lte_cell_lock(&self.nas)
    }

    pub fn lock_nr_cell_pci(&self, arfcn: u32, pci: u16, scs_khz: u32, band: u16) -> Result<(), Error> {
        nas::set_nr_cell_lock_pci(&self.nas, arfcn, pci, scs_khz, band)
    }

    pub fn lock_nr_cell_arfcn(&self, arfcn: u32, scs_khz: u32) -> Result<(), Error> {
        nas::set_nr_cell_lock_arfcn(&self.nas, arfcn, scs_khz)
    }

    pub fn clear_nr_cell_lock(&self) -> Result<bool, Error> {
        nas::clear_nr_cell_lock(&self.nas)
    }

    /// Restore RAT Auto and hardware-default LTE / NR-SA / NR-NSA / legacy band masks.
    pub fn restore_defaults(&self, permanent: bool) -> Result<BandCapabilities, Error> {
        let caps = self.query_band_caps()?;
        let update = SelectionUpdate {
            mode_pref: Some(RatPreset::Auto.mode_mask()),
            band_pref: if caps.legacy_mask != 0 {
                Some(caps.legacy_mask)
            } else {
                None
            },
            ext_lte_band_pref: if !caps.lte_bands.is_empty() {
                Some(caps.lte_ext_mask())
            } else {
                None
            },
            nr5g_sa_band_pref: if !caps.nr5g_bands.is_empty() {
                Some(caps.nr5g_mask())
            } else {
                None
            },
            nr5g_nsa_band_pref: if !caps.nr5g_bands.is_empty() {
                Some(caps.nr5g_mask())
            } else {
                None
            },
            service_domain: Some(nas::SERVICE_DOMAIN_CS_PS),
            usage_setting: Some(nas::USAGE_DATA_CENTRIC),
            voice_domain: Some(nas::VOICE_PS_PREFERRED),
            permanent,
        };
        self.apply_update(&update)?;
        Ok(caps)
    }
}

fn query_cell_location_with_retry(
    nas: &Client,
    registered: bool,
) -> Result<Option<CellLocationInfo>, Error> {
    match nas::get_cell_location_info(nas) {
        Err(Error::Qmi(ERR_NO_NETWORK_FOUND)) if registered => {
            std::thread::sleep(CELL_LOC_RETRY_DELAY);
            nas::get_cell_location_info(nas)
        }
        other => other,
    }
}

/// Send an arbitrary raw QMI request to any QRTR service ID.
pub fn send_raw(
    service_id: u32,
    msg_id: u16,
    tlvs: Vec<(u8, Vec<u8>)>,
    timeout: Duration,
) -> Result<Message, Error> {
    let client = Client::connect(service_id, LOOKUP_TIMEOUT)?;
    let mut msg = Message::request(msg_id);
    for (tag, val) in tlvs {
        msg = msg.with(tag, val);
    }
    client.request(msg, timeout)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bands::bands_to_mask_words;

    #[test]
    fn formatted_diag_is_pure_ascii() {
        let snap = NetworkSnapshot {
            sim_slot: 1,
            timestamp_unix: 1_766_000_000,
            host_info: HostSystemInfo {
                kernel_release: Some("7.3.7-bixi".to_owned()),
                proc_version: Some("Linux version 7.3.7-bixi".to_owned()),
                modules: vec![sysinfo::ModuleStatus {
                    name: "qcom_q6v5_pas".to_owned(),
                    present: true,
                    state: "live".to_owned(),
                    refcnt: Some(1),
                }],
            },
            device_info: Some(ModemDeviceInfo {
                manufacturer: Some("QUALCOMM".to_owned()),
                model: Some("SDX75".to_owned()),
                revision: Some("MPSS.DE.7.0".to_owned()),
                hw_revision: Some("REV1".to_owned()),
                sw_version: Some("SW7.0".to_owned()),
            }),
            operating_mode: Some(0),
            serving: ServingSystem {
                registration: 1,
                cs_attach: 1,
                ps_attach: 1,
                selected_network: 2,
                radios: vec![nas::RADIO_5GNR],
                roaming: Some(false),
                mcc: Some(460),
                mnc: Some(11),
                operator_name: Some("China Telecom".to_owned()),
                lac: None,
                cell_id: Some(0x1234),
                lte_tac: Some(555),
                service_status: Some(2),
                service_capability: Some(3),
            },
            system_info: Some(SystemInfo {
                nr5g_avail: Some(1),
                dcnr_restricted: Some(0),
                sim_reject_state: Some(1),
                lte_sys: None,
                nr5g_sys: None,
            }),
            rf_bands: vec![
                RfBandEntry {
                    radio: nas::RADIO_5GNR,
                    band_enum: 269,
                    band_name: "NR n78".to_owned(),
                    channel: 633984,
                    bandwidth: Some(17),
                },
                RfBandEntry {
                    radio: nas::RADIO_5GNR,
                    band_enum: 257,
                    band_name: "NR n28".to_owned(),
                    channel: 155570,
                    bandwidth: Some(9),
                },
            ],
            lte_ca_info: Some(LteCaInfo {
                dl_bandwidth: Some(5),
                pcell: Some(nas::LteCaPCell {
                    pci: 321,
                    rx_channel: 1650,
                    bandwidth: 5,
                    band_enum: 122,
                    band_name: "LTE B3".to_owned(),
                }),
                scells: vec![nas::LteCaSCell {
                    index: 1,
                    pci: 322,
                    rx_channel: 100,
                    bandwidth: 4,
                    band_enum: 120,
                    band_name: "LTE B1".to_owned(),
                    state: nas::SCELL_STATE_ACTIVATED,
                }],
            }),
            arfcn_list: Some(ArfcnList {
                lte_rrc: Some(4),
                nr_rrc: Some(1),
                nr_serving: Some(vec![633984, 627264]),
                nr_neighbor: Some(vec![155570, 504990]),
            }),
            wds_info: Some(WdsSessionInfo {
                apn: Some("ctnet".to_owned()),
                mtu: Some(1492),
                channel_rates: Some(wds::ChannelRates {
                    tx_bps: 20_000_000,
                    rx_bps: 350_000_000,
                    max_tx_bps: 150_000_000,
                    max_rx_bps: 5_000_000_000,
                    extended: true,
                    ext_unit: Some(2),
                }),
                active_profile: Some(wds::WdsProfileInfo {
                    profile_type: 0,
                    profile_index: 1,
                    name: Some("internet".to_owned()),
                    apn: Some("ctnet".to_owned()),
                    pdp_type: Some(3),
                    vlan_range: None,
                    umts_qos: None,
                    lte_qos: Some(wds::LteQosParameters {
                        qci: 9,
                        guaranteed_dl_bps: 0,
                        max_dl_bps: 1_000_000_000,
                        guaranteed_ul_bps: 0,
                        max_ul_bps: 150_000_000,
                    }),
                }),
                qos_supported: Some(true),
                qos_bound: true,
                qos_bind_subscription: Some(1),
                bound: true,
                bound_ip_families: vec![wds::IP_FAMILY_IPV4],
                diagnostics: vec!["WDSv4 0x0023: OK tlvs=[0x02:4,0x01:16]".to_owned()],
                ..WdsSessionInfo::default()
            }),
            diag_state: Some(DiagState {
                enabled: true,
                connected: true,
                handshake_done: true,
                permission_denied: false,
                transport: Some("QRTR 4097".to_owned()),
                status: "Captured 5GSM 0xC2".to_owned(),
                packets_seen: 4,
                last_capture: Some(crate::diag::DiagCapture {
                    source: "5GSM 0xC2".to_owned(),
                    log_id: crate::diag::LOG_NR_NAS_5GSM_PLAIN_IN,
                    timestamp_unix: 1_766_000_005,
                    is_5g: true,
                    pdu_session_id: Some(1),
                    apn_or_dnn: Some("3gnet".to_owned()),
                    dl_ambr_bps: Some(500_000_000),
                    ul_ambr_bps: Some(100_000_000),
                    five_qi: Some(9),
                    qfi: Some(1),
                    qci: None,
                    summary: "5GSM 0xC2 (id=0xb800 psi=1 dnn=3gnet ambr=500.0 Mbps/100.0 Mbps qos=5QI=9)".to_owned(),
                }),
                nr_neighbors: vec![crate::diag::NrNeighborCell {
                    arfcn: 627_264,
                    pci: 412,
                    is_serving: false,
                    rsrp_centi_dbm: Some(-9575),
                    rsrq_centi_db: Some(-1250),
                    num_beams: 2,
                }],
                nr_meas_note: Some("0xB97F v3.0: 1 cells".to_owned()),
                ..DiagState::default()
            }),
            signal: Some(SignalInfo {
                nr_rsrp_dbm: Some(-90),
                nr_rsrq_db: Some(-10),
                nr_snr_db: Some(20.5),
                ..SignalInfo::default()
            }),
            cell_location: Some(CellLocationInfo {
                lte: Some(nas::LteCellInfo {
                    idle: false,
                    mcc: "460".to_owned(),
                    mnc: "11".to_owned(),
                    tac: 12345,
                    global_cell_id: 0x123456,
                    earfcn: 1650,
                    pci: 321,
                    neighbors: vec![nas::LteNeighborCell {
                        pci: 322,
                        rsrq_raw: -115,
                        rsrp_raw: -980,
                        rssi_raw: -700,
                    }],
                }),
                lte_inter_freq: vec![nas::LteInterFreqGroup {
                    earfcn: 68586,
                    cells: vec![nas::LteNeighborCell {
                        pci: 501,
                        rsrq_raw: -125,
                        rsrp_raw: -1045,
                        rssi_raw: -780,
                    }],
                }],
                ..CellLocationInfo::default()
            }),
            phy_channel: Some(nas::PhyChannelInfo {
                radio: Some(nas::RADIO_5GNR),
                pci: Some(331),
                bw_code: Some(17),
                extra_u16: Some(269),
            }),
            prefs: Some(SelectionPreferences {
                mode_pref: Some(rat_mode::AUTO_ALL),
                ext_lte_band_pref: Some(bands_to_mask_words::<4>(&[1, 3, 41])),
                nr5g_sa_band_pref: Some(bands_to_mask_words::<8>(&[1, 78])),
                nr5g_nsa_band_pref: Some(bands_to_mask_words::<8>(&[78])),
                service_domain: Some(nas::SERVICE_DOMAIN_CS_PS),
                usage_setting: Some(nas::USAGE_DATA_CENTRIC),
                voice_domain: Some(nas::VOICE_PS_PREFERRED),
                ..SelectionPreferences::default()
            }),
            warnings: Vec::new(),
        };
        let text = format_snapshot(&snap);
        assert!(text.is_ascii(), "diag report must be pure ASCII");
        assert!(text.contains("Active SIM Slot : SIM 1"));
        assert!(text.contains("China Telecom"));
        assert!(text.contains("NR n78"));
        assert!(text.contains("NR 100 MHz"));
        assert!(text.contains("NR n28"));
        assert!(text.contains("CA: 2 carriers, total 120 MHz"));
        assert!(text.contains("[PCC ]"));
        assert!(text.contains("[SCC1]"));
        assert!(text.contains("LTE Cphy CA Info (0x00AC)"));
        assert!(text.contains("[SCell1]"));
        assert!(text.contains("Activated"));
        assert!(text.contains("[LTE Intra] EARFCN=1650  PCI=322"));
        assert!(text.contains("-98.0 dBm"));
        assert!(text.contains("[LTE Inter] EARFCN=68586  PCI=501"));
        assert!(text.contains("PHY Channel (0x0148)"));
        assert!(text.contains("RAT=NR5G (12)  PCI=331  BW=NR 100 MHz (enum 17)  extra_u16=269"));
        assert!(text.contains("NR ARFCN List (0x00D2)"));
        assert!(text.contains("NR-CA           : 2 carriers"));
        assert!(text.contains("633984, 627264"));
        assert!(text.contains("NR Neighbors    : 155570, 504990"));
        assert!(text.contains("7.3.7-bixi"));
        assert!(text.contains("MPSS.DE.7.0"));
        assert!(text.contains("5.00 Gbps"));
        assert!(text.contains("Air Max(0x10)"));
        assert!(text.contains("Carrier AMBR    : DL 500.0 Mbps / UL 100.0 Mbps"));
        assert!(text.contains("Live 5QI / QCI  : 5QI 9 (QFI 1)"));
        assert!(text.contains("NR Meas (0xB97F): [N]PCI=412/CH=627264/-95.8dBm/-12.5dB"));
        assert!(text.contains("QCI 9"));
        assert!(text.contains("WDSv4 0x0023: OK tlvs=[0x02:4,0x01:16]"));
        assert!(text.contains("QoS Svc (0x04)  : Supported  bound=true  sub=1"));
        assert!(text.contains("SA + NSA"));
        assert!(text.contains("PS Preferred"));
    }

    #[test]
    fn effective_cell_summary_falls_back_to_rf_band_sysinfo_and_serving() {
        let snap = NetworkSnapshot {
            sim_slot: 1,
            timestamp_unix: 1_766_000_000,
            host_info: HostSystemInfo::default(),
            device_info: None,
            operating_mode: Some(0),
            serving: ServingSystem {
                registration: 1,
                cs_attach: 2,
                ps_attach: 1,
                selected_network: 2,
                radios: vec![nas::RADIO_5GNR],
                roaming: Some(false),
                mcc: Some(460),
                mnc: Some(1),
                operator_name: Some("China Unicom".to_owned()),
                lac: None,
                cell_id: Some(0x999),
                lte_tac: Some(777),
                service_status: Some(2),
                service_capability: Some(2),
            },
            system_info: Some(SystemInfo {
                nr5g_avail: None,
                dcnr_restricted: None,
                sim_reject_state: None,
                lte_sys: None,
                nr5g_sys: Some(nas::RatSystemInfo {
                    service_status: Some(2),
                    true_service_status: Some(2),
                    domain: Some(2),
                    service_capability: Some(2),
                    roaming: None,
                    forbidden: None,
                    lac: None,
                    cell_id: Some(0x55aa),
                    tac: Some(123456),
                    mcc: Some("460".to_owned()),
                    mnc: Some("01".to_owned()),
                    reject_cause: None,
                }),
            }),
            rf_bands: vec![RfBandEntry {
                radio: nas::RADIO_5GNR,
                band_enum: 269,
                band_name: "NR n78".to_owned(),
                channel: 633984,
                bandwidth: Some(17),
            }],
            lte_ca_info: None,
            arfcn_list: None,
            wds_info: None,
            diag_state: None,
            signal: None,
            cell_location: None,
            phy_channel: None,
            prefs: None,
            warnings: vec!["NAS cell location: QMI error 0x000d (NoNetworkFound)".to_owned()],
        };
        let summary = snap.effective_cell_summary();
        assert_eq!(summary.pci, None);
        assert_eq!(summary.arfcn, Some(633984));
        assert_eq!(summary.tac, Some(123456));
        assert_eq!(summary.cell_id, Some(0x55aa));
        assert!(summary.from_fallback);
        let text = format_snapshot(&snap);
        assert!(text.contains("Cell Fallback   : ARFCN=633984  TAC=123456  CID=0x55aa"));
    }

    #[test]
    fn effective_carriers_fuses_nr_ca_from_arfcn_list() {
        let snap = NetworkSnapshot {
            sim_slot: 2,
            timestamp_unix: 1_766_000_000,
            host_info: HostSystemInfo::default(),
            device_info: None,
            operating_mode: Some(0),
            serving: ServingSystem {
                registration: 1,
                cs_attach: 2,
                ps_attach: 1,
                selected_network: 2,
                radios: vec![nas::RADIO_5GNR],
                roaming: Some(false),
                mcc: Some(460),
                mnc: Some(1),
                operator_name: Some("China Unicom".to_owned()),
                lac: None,
                cell_id: Some(0x100),
                lte_tac: Some(200),
                service_status: Some(2),
                service_capability: Some(2),
            },
            system_info: None,
            rf_bands: vec![RfBandEntry {
                radio: nas::RADIO_5GNR,
                band_enum: 269,
                band_name: "NR n78".to_owned(),
                channel: 633984,
                bandwidth: Some(17), // NR 100 MHz
            }],
            lte_ca_info: None,
            arfcn_list: Some(ArfcnList {
                lte_rrc: None,
                nr_rrc: Some(1),
                nr_serving: Some(vec![633984, 627264]),
                nr_neighbor: None,
            }),
            wds_info: None,
            diag_state: None,
            signal: None,
            cell_location: Some(CellLocationInfo {
                nr5g: Some(nas::Nr5gCellInfo {
                    mcc: "460".to_owned(),
                    mnc: "01".to_owned(),
                    tac: 200,
                    global_cell_id: 0x100,
                    pci: 331,
                    arfcn: Some(633984),
                    rsrq_raw: -110,
                    rsrp_raw: -900,
                    snr_raw: 180,
                }),
                ..CellLocationInfo::default()
            }),
            phy_channel: None,
            prefs: None,
            warnings: Vec::new(),
        };
        let rows = snap.effective_carriers();
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].role, "PCC");
        assert_eq!(rows[0].rat, "NR");
        assert_eq!(rows[0].band, "n78");
        assert_eq!(rows[0].bandwidth.as_deref(), Some("100 MHz"));
        assert_eq!(rows[0].arfcn, Some(633984));
        assert_eq!(rows[0].pci, Some(331));
        assert!((rows[0].freq_mhz.unwrap() - 3509.76).abs() < 0.001);
        assert_eq!(rows[1].role, "SCC1");
        assert_eq!(rows[1].rat, "NR");
        assert_eq!(rows[1].band, "n78");
        assert_eq!(rows[1].arfcn, Some(627264));
        assert!((rows[1].freq_mhz.unwrap() - 3408.96).abs() < 0.001);
        assert_eq!(rows[1].pci, None);
        let text = format_snapshot(&snap);
        assert!(text.contains("[SCC1] NR n78  CH=627264  3408.96 MHz"));
    }

    #[test]
    fn effective_cell_summary_backfills_pci_from_phy_channel_in_idle() {
        // 5G SA RRC Idle: 0x0043 returns NoNetworkFound (cell_location=None) while
        // 0x0148 still reports radio=12, PCI=331, BW enum 17 (NR 100 MHz).
        let snap = NetworkSnapshot {
            sim_slot: 1,
            timestamp_unix: 1_766_000_000,
            host_info: HostSystemInfo::default(),
            device_info: None,
            operating_mode: Some(0),
            serving: ServingSystem {
                registration: 1,
                cs_attach: 2,
                ps_attach: 1,
                selected_network: 2,
                radios: vec![nas::RADIO_5GNR],
                roaming: Some(false),
                mcc: Some(460),
                mnc: Some(11),
                operator_name: Some("China Telecom".to_owned()),
                lac: None,
                cell_id: Some(0x999),
                lte_tac: Some(777),
                service_status: Some(2),
                service_capability: Some(2),
            },
            system_info: Some(SystemInfo {
                nr5g_avail: None,
                dcnr_restricted: None,
                sim_reject_state: None,
                lte_sys: None,
                nr5g_sys: Some(nas::RatSystemInfo {
                    service_status: Some(2),
                    true_service_status: Some(2),
                    domain: Some(2),
                    service_capability: Some(2),
                    roaming: None,
                    forbidden: None,
                    lac: None,
                    cell_id: Some(0x55aa),
                    tac: Some(123456),
                    mcc: Some("460".to_owned()),
                    mnc: Some("11".to_owned()),
                    reject_cause: None,
                }),
            }),
            rf_bands: vec![RfBandEntry {
                radio: nas::RADIO_5GNR,
                band_enum: 269,
                band_name: "NR n78".to_owned(),
                channel: 633984,
                bandwidth: Some(17),
            }],
            lte_ca_info: None,
            arfcn_list: None,
            wds_info: None,
            diag_state: None,
            signal: None,
            cell_location: None,
            phy_channel: Some(nas::PhyChannelInfo {
                radio: Some(nas::RADIO_5GNR),
                pci: Some(331),
                bw_code: Some(17),
                extra_u16: Some(269),
            }),
            prefs: None,
            warnings: vec!["NAS cell location: QMI error 0x000d (NoNetworkFound)".to_owned()],
        };
        let summary = snap.effective_cell_summary();
        assert_eq!(summary.pci, Some(331));
        assert_eq!(summary.arfcn, Some(633984));
        assert_eq!(summary.tac, Some(123456));
        assert_eq!(summary.cell_id, Some(0x55aa));
        assert!(summary.from_fallback);

        // The PCC row must inherit the 0x0148 PCI when 0x0043 has no cell.
        let rows = snap.effective_carriers();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0].role, "PCC");
        assert_eq!(rows[0].rat, "NR");
        assert_eq!(rows[0].pci, Some(331));

        let text = format_snapshot(&snap);
        assert!(text.contains("PHY Channel (0x0148)"));
        assert!(text.contains("RAT=NR5G (12)  PCI=331  BW=NR 100 MHz (enum 17)  extra_u16=269"));
        assert!(text.contains("Cell Fallback   : ARFCN=633984  TAC=123456  CID=0x55aa  PCI=331"));
    }
}
