//! QMI NAS (0x03): Serving System (0x0024), System Info (0x004D), RF Band Info (0x0031),
//! Signal Info (0x004F), Cell Location Info (0x0043), and Get/Set System Selection
//! Preference (0x0034 / 0x0033).

use std::time::Duration;

use crate::bands::{
    active_band_name, bands_to_mask_words, decode_mask_le, dl_bandwidth_mhz, dl_bandwidth_name,
    encode_mask_le, format_mhz, mask64_to_bands, mask_words_to_bands, rat_mode, NrMode,
};
use crate::qmi::{Client, Error, Message, ERR_INFO_UNAVAILABLE, ERR_NOT_SUPPORTED};

pub const GET_RF_BAND_INFO: u16 = 0x0031;
pub const SET_SYSTEM_SELECTION_PREFERENCE: u16 = 0x0033;
pub const GET_SYSTEM_SELECTION_PREFERENCE: u16 = 0x0034;
pub const GET_CELL_LOCATION_INFO: u16 = 0x0043;
pub const GET_SERVING_SYSTEM: u16 = 0x0024;
pub const GET_SYSTEM_INFO: u16 = 0x004d;
pub const GET_SIGNAL_INFO: u16 = 0x004f;
pub const GET_LTE_CPHY_CA_INFO: u16 = 0x00ac;

const TIMEOUT: Duration = Duration::from_secs(8);

pub const RADIO_GSM: u8 = 4;
pub const RADIO_UMTS: u8 = 5;
pub const RADIO_LTE: u8 = 8;
pub const RADIO_TD_SCDMA: u8 = 9;
pub const RADIO_5GNR: u8 = 12;

// Service domain preference (TLV 0x18 in both Get and Set SSP).
pub const SERVICE_DOMAIN_CS_ONLY: u32 = 0;
pub const SERVICE_DOMAIN_PS_ONLY: u32 = 1;
pub const SERVICE_DOMAIN_CS_PS: u32 = 2;
pub const SERVICE_DOMAIN_PS_ATTACH: u32 = 3;
pub const SERVICE_DOMAIN_PS_DETACH: u32 = 4;

// Usage setting (Get TLV 0x1F, Set TLV 0x21).
pub const USAGE_UNKNOWN: u32 = 0;
pub const USAGE_VOICE_CENTRIC: u32 = 1;
pub const USAGE_DATA_CENTRIC: u32 = 2;

// Voice domain preference (Get TLV 0x20, Set TLV 0x23).
pub const VOICE_CS_ONLY: u32 = 0;
pub const VOICE_PS_ONLY: u32 = 1;
pub const VOICE_CS_PREFERRED: u32 = 2;
pub const VOICE_PS_PREFERRED: u32 = 3;

// Change duration (Set TLV 0x17).
pub const CHANGE_POWER_CYCLE: u8 = 0x00;
pub const CHANGE_PERMANENT: u8 = 0x01;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Technology {
    None,
    G2,
    G3,
    G4,
    G5,
}

impl Technology {
    pub fn as_str(self) -> &'static str {
        match self {
            Technology::None => "NONE",
            Technology::G2 => "2G",
            Technology::G3 => "3G",
            Technology::G4 => "4G",
            Technology::G5 => "5G",
        }
    }
}

pub fn radio_technology(radio: u8) -> Technology {
    match radio {
        RADIO_5GNR => Technology::G5,
        RADIO_LTE => Technology::G4,
        RADIO_UMTS | RADIO_TD_SCDMA => Technology::G3,
        RADIO_GSM => Technology::G2,
        _ => Technology::None,
    }
}

pub fn radio_name(radio: u8) -> &'static str {
    match radio {
        RADIO_GSM => "GSM",
        RADIO_UMTS => "UMTS",
        RADIO_LTE => "LTE",
        RADIO_TD_SCDMA => "TD-SCDMA",
        RADIO_5GNR => "NR5G",
        _ => "UNKNOWN",
    }
}

pub fn radio_names(radios: &[u8]) -> String {
    if radios.is_empty() {
        return "none".to_owned();
    }
    radios
        .iter()
        .map(|&r| match r {
            RADIO_GSM | RADIO_UMTS | RADIO_LTE | RADIO_TD_SCDMA | RADIO_5GNR => {
                radio_name(r).to_owned()
            }
            other => format!("radio({other})"),
        })
        .collect::<Vec<_>>()
        .join(", ")
}

pub fn registration_name(reg: u8) -> &'static str {
    match reg {
        0 => "Not Registered",
        1 => "Registered",
        2 => "Searching",
        3 => "Registration Denied",
        4 => "Unknown",
        _ => "Other",
    }
}

pub fn attach_name(state: u8) -> &'static str {
    match state {
        1 => "Attached",
        2 => "Detached",
        _ => "Unknown",
    }
}

pub fn service_domain_name(v: Option<u32>) -> &'static str {
    match v {
        Some(SERVICE_DOMAIN_CS_ONLY) => "CS Only",
        Some(SERVICE_DOMAIN_PS_ONLY) => "PS Only",
        Some(SERVICE_DOMAIN_CS_PS) => "CS + PS",
        Some(SERVICE_DOMAIN_PS_ATTACH) => "PS Attach",
        Some(SERVICE_DOMAIN_PS_DETACH) => "PS Detach",
        Some(_) => "Unknown",
        None => "Unset",
    }
}

pub fn usage_name(v: Option<u32>) -> &'static str {
    match v {
        Some(USAGE_VOICE_CENTRIC) => "Voice Centric",
        Some(USAGE_DATA_CENTRIC) => "Data Centric",
        Some(USAGE_UNKNOWN) => "Unknown",
        Some(_) => "Other",
        None => "Unset",
    }
}

pub fn voice_domain_name(v: Option<u32>) -> &'static str {
    match v {
        Some(VOICE_CS_ONLY) => "CS Only",
        Some(VOICE_PS_ONLY) => "PS Only",
        Some(VOICE_CS_PREFERRED) => "CS Preferred",
        Some(VOICE_PS_PREFERRED) => "PS Preferred",
        Some(_) => "Unknown",
        None => "Unset",
    }
}

pub fn sim_reject_name(v: Option<u32>) -> &'static str {
    match v {
        Some(0) => "Unavailable",
        Some(1) => "Available",
        Some(2) => "CS Invalid",
        Some(3) => "PS Invalid",
        Some(4) => "CS+PS Invalid",
        Some(_) => "Other",
        None => "Unknown",
    }
}

fn decode_plmn_name_ascii(mcc: u16, mnc: u16, raw: &[u8]) -> String {
    if mcc == 460 {
        return match mnc {
            0 | 2 | 4 | 7 | 8 => "China Mobile",
            1 | 6 | 9 => "China Unicom",
            3 | 5 | 11 => "China Telecom",
            15 => "China Broadnet",
            _ => "China",
        }
        .to_owned();
    }
    if !raw.is_empty() && raw.iter().all(|&b| (0x20..=0x7e).contains(&b)) {
        if let Ok(s) = std::str::from_utf8(raw) {
            return s.trim().to_owned();
        }
    }
    if raw.len() >= 2 && raw.len() % 2 == 0 {
        let units: Vec<u16> = raw
            .chunks_exact(2)
            .map(|c| u16::from_be_bytes([c[0], c[1]]))
            .collect();
        if let Ok(s) = String::from_utf16(&units) {
            let ascii: String = s
                .chars()
                .filter(|c| c.is_ascii_graphic() || *c == ' ')
                .collect();
            if !ascii.trim().is_empty() {
                return ascii.trim().to_owned();
            }
        }
    }
    format!("{mcc:03}-{mnc:02}")
}

/// Decode 3-byte 3GPP TS 24.008 BCD PLMN into `(mcc, mnc)` strings.
pub fn decode_bcd_plmn(plmn: &[u8; 3]) -> (String, String) {
    let d = |n: u8| -> char {
        if n <= 9 {
            (b'0' + n) as char
        } else {
            '?'
        }
    };
    let mcc = format!("{}{}{}", d(plmn[0] & 0x0f), d(plmn[0] >> 4), d(plmn[1] & 0x0f));
    let mnc3 = plmn[1] >> 4;
    let mnc = if mnc3 == 0x0f {
        format!("{}{}", d(plmn[2] & 0x0f), d(plmn[2] >> 4))
    } else {
        format!("{}{}{}", d(plmn[2] & 0x0f), d(plmn[2] >> 4), d(mnc3))
    };
    (mcc, mnc)
}

// ---------------------------------------------------------------------------
// Get Serving System (0x0024)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServingSystem {
    pub registration: u8,
    pub cs_attach: u8,
    pub ps_attach: u8,
    pub selected_network: u8,
    pub radios: Vec<u8>,
    pub roaming: Option<bool>,
    pub mcc: Option<u16>,
    pub mnc: Option<u16>,
    pub operator_name: Option<String>,
}

impl ServingSystem {
    pub fn registered(&self) -> bool {
        self.registration == 1
    }

    pub fn technology(&self) -> Technology {
        if !self.registered() {
            return Technology::None;
        }
        self.radios
            .iter()
            .map(|&r| radio_technology(r))
            .max()
            .unwrap_or(Technology::None)
    }
}

pub fn parse_serving_system(msg: &Message) -> Result<ServingSystem, Error> {
    let v = msg.tlv(0x01).ok_or(Error::Malformed("missing serving system TLV 0x01"))?;
    if v.len() < 5 {
        return Err(Error::Malformed("short serving system TLV 0x01"));
    }
    let n = v[4] as usize;
    if v.len() < 5 + n {
        return Err(Error::Malformed("truncated serving system radio list"));
    }
    let radios = v[5..5 + n].to_vec();
    let roaming = match msg.tlv(0x10) {
        Some(&[r]) if r <= 1 => Some(r == 0),
        _ => None,
    };
    let mut mcc = None;
    let mut mnc = None;
    let mut operator_name = None;
    if let Some(p) = msg.tlv(0x12) {
        if p.len() >= 5 {
            let c = u16::from_le_bytes([p[0], p[1]]);
            let n = u16::from_le_bytes([p[2], p[3]]);
            let len = p[4] as usize;
            if p.len() >= 5 + len {
                mcc = Some(c);
                mnc = Some(n);
                operator_name = Some(decode_plmn_name_ascii(c, n, &p[5..5 + len]));
            }
        }
    }
    Ok(ServingSystem {
        registration: v[0],
        cs_attach: v[1],
        ps_attach: v[2],
        selected_network: v[3],
        radios,
        roaming,
        mcc,
        mnc,
        operator_name,
    })
}

pub fn get_serving_system(nas: &Client) -> Result<ServingSystem, Error> {
    let reply = nas.call(Message::request(GET_SERVING_SYSTEM), TIMEOUT)?;
    parse_serving_system(&reply)
}

// ---------------------------------------------------------------------------
// Get System Info (0x004D)
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Nr5gState {
    Serving,
    NsaOfferedUnrestricted,
    NsaOfferedDcnrUnknown,
    NsaOfferedDcnrRestricted,
    NotOffered,
    Unknown,
}

impl Nr5gState {
    pub fn detail(self) -> &'static str {
        match self {
            Nr5gState::Serving => "NR5G active in serving radios (SA or EN-DC)",
            Nr5gState::NsaOfferedUnrestricted => "NR5G NSA offered, DCNR unrestricted",
            Nr5gState::NsaOfferedDcnrUnknown => "NR5G NSA offered, DCNR unknown",
            Nr5gState::NsaOfferedDcnrRestricted => "NR5G NSA offered, DCNR restricted",
            Nr5gState::NotOffered => "No NR5G offered (TLV 0x4e=0)",
            Nr5gState::Unknown => "NR5G state unknown (TLV 0x4e missing/invalid)",
        }
    }

    pub fn short_label(self) -> &'static str {
        match self {
            Nr5gState::Serving => "NR5G SERVING",
            Nr5gState::NsaOfferedUnrestricted => "NSA OFFERED",
            Nr5gState::NsaOfferedDcnrUnknown => "NSA (DCNR ?)",
            Nr5gState::NsaOfferedDcnrRestricted => "DCNR RESTRICTED",
            Nr5gState::NotOffered => "NO NR5G",
            Nr5gState::Unknown => "UNKNOWN",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct SystemInfo {
    pub nr5g_avail: Option<u8>,
    pub dcnr_restricted: Option<u8>,
    pub sim_reject_state: Option<u32>,
}

impl SystemInfo {
    pub fn nr5g_state(&self) -> Nr5gState {
        match self.nr5g_avail {
            Some(0) => Nr5gState::NotOffered,
            Some(1) => match self.dcnr_restricted {
                Some(0) => Nr5gState::NsaOfferedUnrestricted,
                Some(1) => Nr5gState::NsaOfferedDcnrRestricted,
                _ => Nr5gState::NsaOfferedDcnrUnknown,
            },
            _ => Nr5gState::Unknown,
        }
    }

    /// Combine Serving System radio list with System Info NR5G/DCNR TLVs.
    pub fn effective_nr5g(&self, serving: &ServingSystem) -> (Technology, Nr5gState) {
        let tech = serving.technology();
        match tech {
            Technology::G5 => (Technology::G5, Nr5gState::Serving),
            Technology::G4 => {
                let st = self.nr5g_state();
                let shown = match st {
                    Nr5gState::NsaOfferedUnrestricted | Nr5gState::NsaOfferedDcnrUnknown => {
                        Technology::G5
                    }
                    _ => Technology::G4,
                };
                (shown, st)
            }
            other => (other, Nr5gState::NotOffered),
        }
    }
}

pub fn parse_system_info(msg: &Message) -> SystemInfo {
    let nr5g_avail = match msg.tlv(0x4e) {
        Some(&[v]) => Some(v),
        _ => None,
    };
    let dcnr_restricted = match msg.tlv(0x4f) {
        Some(&[v]) => Some(v),
        _ => None,
    };
    let sim_reject_state = match msg.tlv(0x27) {
        Some(&[a, b, c, d]) => Some(u32::from_le_bytes([a, b, c, d])),
        _ => None,
    };
    SystemInfo {
        nr5g_avail,
        dcnr_restricted,
        sim_reject_state,
    }
}

pub fn get_system_info(nas: &Client) -> Result<SystemInfo, Error> {
    let reply = nas.call(Message::request(GET_SYSTEM_INFO), TIMEOUT)?;
    Ok(parse_system_info(&reply))
}

// ---------------------------------------------------------------------------
// Get RF Band Info (0x0031)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RfBandEntry {
    pub radio: u8,
    pub band_enum: u16,
    pub band_name: String,
    pub channel: u32,
    pub bandwidth: Option<u32>,
}

impl RfBandEntry {
    pub fn bandwidth_name(&self) -> &'static str {
        self.bandwidth.map(dl_bandwidth_name).unwrap_or("-")
    }

    pub fn bandwidth_mhz(&self) -> Option<f32> {
        self.bandwidth.and_then(dl_bandwidth_mhz)
    }
}

/// Aggregate carrier count and total downlink bandwidth summary.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct CarrierSummary {
    pub count: usize,
    pub total_mhz: f32,
    pub known_bw_count: usize,
    pub unknown_bw_count: usize,
}

impl CarrierSummary {
    pub fn is_ca(&self) -> bool {
        self.count >= 2
    }

    pub fn format_en(&self) -> String {
        match self.count {
            0 => "No active carriers".to_owned(),
            1 => {
                if self.known_bw_count == 1 {
                    format!("Single carrier, {}", format_mhz(self.total_mhz))
                } else {
                    "Single carrier".to_owned()
                }
            }
            n => {
                if self.unknown_bw_count == 0 {
                    format!("CA: {n} carriers, total {}", format_mhz(self.total_mhz))
                } else if self.known_bw_count > 0 {
                    format!(
                        "CA: {n} carriers, {} known ({} unknown)",
                        format_mhz(self.total_mhz),
                        self.unknown_bw_count
                    )
                } else {
                    format!("CA: {n} carriers")
                }
            }
        }
    }

    pub fn format_zh(&self) -> String {
        match self.count {
            0 => "无活跃载波".to_owned(),
            1 => {
                if self.known_bw_count == 1 {
                    format!("单载波，{}", format_mhz(self.total_mhz))
                } else {
                    "单载波".to_owned()
                }
            }
            n => {
                if self.unknown_bw_count == 0 {
                    format!("CA 聚合：{n} 载波，总带宽 {}", format_mhz(self.total_mhz))
                } else if self.known_bw_count > 0 {
                    format!(
                        "CA 聚合：{n} 载波，已知 {}（{} 个带宽未知）",
                        format_mhz(self.total_mhz),
                        self.unknown_bw_count
                    )
                } else {
                    format!("CA 聚合：{n} 载波")
                }
            }
        }
    }
}

pub fn summarize_carriers(bands: &[RfBandEntry]) -> CarrierSummary {
    let mut total_mhz = 0.0_f32;
    let mut known_bw_count = 0usize;
    let mut unknown_bw_count = 0usize;
    for b in bands {
        if let Some(mhz) = b.bandwidth_mhz() {
            total_mhz += mhz;
            known_bw_count += 1;
        } else {
            unknown_bw_count += 1;
        }
    }
    CarrierSummary {
        count: bands.len(),
        total_mhz,
        known_bw_count,
        unknown_bw_count,
    }
}

/// Pair each active carrier with its bandwidth from TLV 0x12.
/// Uses 1:1 pairing when counts and radios match; otherwise consumes entries
/// FIFO per radio interface so same-RAT CA never duplicates the first carrier BW.
fn assign_bandwidths(entries: &mut [RfBandEntry], bw_list: &[(u8, u32)]) {
    let exact_order = bw_list.len() == entries.len()
        && bw_list
            .iter()
            .zip(entries.iter())
            .all(|((r, _), e)| *r == e.radio);
    if exact_order {
        for (entry, (_, bw)) in entries.iter_mut().zip(bw_list.iter()) {
            entry.bandwidth = Some(*bw);
        }
        return;
    }
    let mut used = vec![false; bw_list.len()];
    for entry in entries.iter_mut() {
        if let Some((idx, (_, bw))) = bw_list
            .iter()
            .enumerate()
            .find(|(i, (r, _))| !used[*i] && *r == entry.radio)
        {
            used[idx] = true;
            entry.bandwidth = Some(*bw);
        }
    }
}

pub fn parse_rf_band_info(msg: &Message) -> Result<Vec<RfBandEntry>, Error> {
    let mut bw_list: Vec<(u8, u32)> = Vec::new();
    if let Some(bwl) = msg.tlv(0x12) {
        if !bwl.is_empty() {
            let count = bwl[0] as usize;
            if bwl.len() < 1 + count * 5 {
                return Err(Error::Malformed("truncated RF bandwidth list TLV 0x12"));
            }
            for i in 0..count {
                let off = 1 + i * 5;
                let radio = bwl[off];
                let bw = u32::from_le_bytes(bwl[off + 1..off + 5].try_into().unwrap());
                bw_list.push((radio, bw));
            }
        }
    }

    let mut entries = Vec::new();
    if let Some(ext) = msg.tlv(0x11) {
        if ext.is_empty() {
            return Ok(entries);
        }
        let count = ext[0] as usize;
        if ext.len() < 1 + count * 7 {
            return Err(Error::Malformed("truncated extended RF band list TLV 0x11"));
        }
        for i in 0..count {
            let off = 1 + i * 7;
            let radio = ext[off];
            let band_enum = u16::from_le_bytes([ext[off + 1], ext[off + 2]]);
            let channel = u32::from_le_bytes(ext[off + 3..off + 7].try_into().unwrap());
            entries.push(RfBandEntry {
                radio,
                band_enum,
                band_name: active_band_name(band_enum),
                channel,
                bandwidth: None,
            });
        }
        assign_bandwidths(&mut entries, &bw_list);
        return Ok(entries);
    }

    if let Some(list) = msg.tlv(0x01) {
        if list.is_empty() {
            return Ok(entries);
        }
        let count = list[0] as usize;
        if list.len() < 1 + count * 5 {
            return Err(Error::Malformed("truncated RF band list TLV 0x01"));
        }
        for i in 0..count {
            let off = 1 + i * 5;
            let radio = list[off];
            let band_enum = u16::from_le_bytes([list[off + 1], list[off + 2]]);
            let channel = u16::from_le_bytes([list[off + 3], list[off + 4]]) as u32;
            entries.push(RfBandEntry {
                radio,
                band_enum,
                band_name: active_band_name(band_enum),
                channel,
                bandwidth: None,
            });
        }
        assign_bandwidths(&mut entries, &bw_list);
    }
    Ok(entries)
}

pub fn get_rf_band_info(nas: &Client) -> Result<Vec<RfBandEntry>, Error> {
    match nas.call(Message::request(GET_RF_BAND_INFO), TIMEOUT) {
        Ok(reply) => parse_rf_band_info(&reply),
        Err(Error::Qmi(ERR_INFO_UNAVAILABLE)) => Ok(Vec::new()),
        Err(e) => Err(e),
    }
}

// ---------------------------------------------------------------------------
// Get LTE Cphy CA Info (0x00AC) - optional auxiliary LTE carrier aggregation
// ---------------------------------------------------------------------------

pub const SCELL_STATE_DECONFIGURED: u32 = 0;
pub const SCELL_STATE_DEACTIVATED: u32 = 1;
pub const SCELL_STATE_ACTIVATED: u32 = 2;

pub fn scell_state_name(state: u32) -> &'static str {
    match state {
        SCELL_STATE_DECONFIGURED => "Deconfigured",
        SCELL_STATE_DEACTIVATED => "Deactivated",
        SCELL_STATE_ACTIVATED => "Activated",
        _ => "Unknown",
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteCaPCell {
    pub pci: u16,
    pub rx_channel: u16,
    pub bandwidth: u32,
    pub band_enum: u16,
    pub band_name: String,
}

impl LteCaPCell {
    pub fn bandwidth_name(&self) -> &'static str {
        dl_bandwidth_name(self.bandwidth)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteCaSCell {
    pub index: u8,
    pub pci: u16,
    pub rx_channel: u16,
    pub bandwidth: u32,
    pub band_enum: u16,
    pub band_name: String,
    pub state: u32,
}

impl LteCaSCell {
    pub fn bandwidth_name(&self) -> &'static str {
        dl_bandwidth_name(self.bandwidth)
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LteCaInfo {
    /// TLV 0x11: Primary cell DL bandwidth enum (optional fallback).
    pub dl_bandwidth: Option<u32>,
    /// TLV 0x13: Phy CA Agg PCell Info.
    pub pcell: Option<LteCaPCell>,
    /// TLV 0x15 (preferred multi-SCell array) or TLV 0x12 (+ optional 0x14 index).
    pub scells: Vec<LteCaSCell>,
}

impl LteCaInfo {
    pub fn is_empty(&self) -> bool {
        self.dl_bandwidth.is_none() && self.pcell.is_none() && self.scells.is_empty()
    }
}

pub fn parse_lte_cphy_ca_info(msg: &Message) -> Result<LteCaInfo, Error> {
    let dl_bandwidth = match msg.tlv(0x11) {
        Some(b) if b.len() == 4 => Some(u32::from_le_bytes(b.try_into().unwrap())),
        _ => None,
    };

    let pcell = match msg.tlv(0x13) {
        Some(b) if b.len() >= 10 => {
            let pci = u16::from_le_bytes([b[0], b[1]]);
            let rx_channel = u16::from_le_bytes([b[2], b[3]]);
            let bandwidth = u32::from_le_bytes(b[4..8].try_into().unwrap());
            let band_enum = u16::from_le_bytes([b[8], b[9]]);
            Some(LteCaPCell {
                pci,
                rx_channel,
                bandwidth,
                band_enum,
                band_name: active_band_name(band_enum),
            })
        }
        Some(_) => return Err(Error::Malformed("truncated LTE CA PCell TLV 0x13")),
        None => None,
    };

    let mut scells = Vec::new();
    if let Some(arr) = msg.tlv(0x15) {
        if !arr.is_empty() {
            let count = arr[0] as usize;
            if arr.len() < 1 + count * 15 {
                return Err(Error::Malformed("truncated LTE CA SCells TLV 0x15"));
            }
            for i in 0..count {
                let off = 1 + i * 15;
                let pci = u16::from_le_bytes([arr[off], arr[off + 1]]);
                let rx_channel = u16::from_le_bytes([arr[off + 2], arr[off + 3]]);
                let bandwidth = u32::from_le_bytes(arr[off + 4..off + 8].try_into().unwrap());
                let band_enum = u16::from_le_bytes([arr[off + 8], arr[off + 9]]);
                let state = u32::from_le_bytes(arr[off + 10..off + 14].try_into().unwrap());
                let index = arr[off + 14];
                scells.push(LteCaSCell {
                    index,
                    pci,
                    rx_channel,
                    bandwidth,
                    band_enum,
                    band_name: active_band_name(band_enum),
                    state,
                });
            }
        }
    } else if let Some(s) = msg.tlv(0x12) {
        if s.len() < 14 {
            return Err(Error::Malformed("truncated LTE CA SCell TLV 0x12"));
        }
        let pci = u16::from_le_bytes([s[0], s[1]]);
        let rx_channel = u16::from_le_bytes([s[2], s[3]]);
        let bandwidth = u32::from_le_bytes(s[4..8].try_into().unwrap());
        let band_enum = u16::from_le_bytes([s[8], s[9]]);
        let state = u32::from_le_bytes(s[10..14].try_into().unwrap());
        let index = match msg.tlv(0x14) {
            Some(&[idx]) => idx,
            _ => 1,
        };
        scells.push(LteCaSCell {
            index,
            pci,
            rx_channel,
            bandwidth,
            band_enum,
            band_name: active_band_name(band_enum),
            state,
        });
    }

    Ok(LteCaInfo {
        dl_bandwidth,
        pcell,
        scells,
    })
}

/// Optional query for LTE carrier aggregation details (0x00AC).
/// Returns `Ok(None)` when unavailable or unsupported (e.g. NR5G SA-only).
pub fn get_lte_cphy_ca_info(nas: &Client) -> Result<Option<LteCaInfo>, Error> {
    match nas.call(Message::request(GET_LTE_CPHY_CA_INFO), TIMEOUT) {
        Ok(reply) => {
            let info = parse_lte_cphy_ca_info(&reply)?;
            if info.is_empty() {
                Ok(None)
            } else {
                Ok(Some(info))
            }
        }
        Err(Error::Qmi(ERR_INFO_UNAVAILABLE | ERR_NOT_SUPPORTED)) => Ok(None),
        Err(e) => Err(e),
    }
}

// ---------------------------------------------------------------------------
// Get Signal Info (0x004F)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq)]
pub struct SignalInfo {
    pub gsm_rssi_dbm: Option<i8>,
    pub wcdma_rssi_dbm: Option<i8>,
    pub wcdma_ecio_db: Option<f32>,
    pub wcdma_rscp_dbm: Option<i16>,
    pub lte_rssi_dbm: Option<i8>,
    pub lte_rsrq_db: Option<i8>,
    pub lte_rsrp_dbm: Option<i16>,
    pub lte_snr_db: Option<f32>,
    pub nr_rsrp_dbm: Option<i16>,
    pub nr_snr_db: Option<f32>,
    pub nr_rsrq_db: Option<i16>,
}

impl SignalInfo {
    /// Normalized signal percentage (0..=100), preferring NR5G RSRP, then LTE RSRP, then RSSI.
    pub fn percent(&self) -> Option<u8> {
        let map = |v: i32, lo: i32, hi: i32| ((v - lo) * 100 / (hi - lo)).clamp(0, 100) as u8;
        if let Some(rsrp) = self.nr_rsrp_dbm {
            return Some(map(rsrp.into(), -140, -98));
        }
        if let Some(rsrp) = self.lte_rsrp_dbm {
            return Some(map(rsrp.into(), -140, -98));
        }
        if let Some(rssi) = self.wcdma_rssi_dbm.or(self.gsm_rssi_dbm) {
            return Some(map(rssi.into(), -113, -51));
        }
        None
    }
}

fn valid_rsrp(v: i16) -> Option<i16> {
    (-156..=-30).contains(&v).then_some(v)
}

fn valid_rsrq_i16(v: i16) -> Option<i16> {
    (-50..=10).contains(&v).then_some(v)
}

fn valid_snr_tenths(v: i16) -> Option<f32> {
    (-300..=500).contains(&v).then_some(v as f32 / 10.0)
}

fn valid_rssi_i8(v: i8) -> Option<i8> {
    (-127..=-1).contains(&v).then_some(v)
}

pub fn parse_signal_info(msg: &Message) -> SignalInfo {
    let mut out = SignalInfo::default();
    if let Some(&[rssi]) = msg.tlv(0x12) {
        out.gsm_rssi_dbm = valid_rssi_i8(rssi as i8);
    }
    if let Some(w) = msg.tlv(0x13) {
        if w.len() >= 3 {
            out.wcdma_rssi_dbm = valid_rssi_i8(w[0] as i8);
            let ecio = i16::from_le_bytes([w[1], w[2]]);
            if (-64..=0).contains(&ecio) {
                out.wcdma_ecio_db = Some(ecio as f32 / 2.0);
            }
        }
    }
    if let Some(r) = msg.tlv(0x19) {
        if r.len() >= 2 {
            let rscp = i16::from_le_bytes([r[0], r[1]]);
            if (-140..=-10).contains(&rscp) {
                out.wcdma_rscp_dbm = Some(rscp);
            }
        }
    }
    if let Some(lte) = msg.tlv(0x14) {
        if lte.len() >= 6 {
            out.lte_rssi_dbm = valid_rssi_i8(lte[0] as i8);
            let rsrq = lte[1] as i8;
            if (-45..=0).contains(&rsrq) {
                out.lte_rsrq_db = Some(rsrq);
            }
            out.lte_rsrp_dbm = valid_rsrp(i16::from_le_bytes([lte[2], lte[3]]));
            out.lte_snr_db = valid_snr_tenths(i16::from_le_bytes([lte[4], lte[5]]));
        }
    }
    if let Some(nr) = msg.tlv(0x17) {
        if nr.len() >= 4 {
            out.nr_rsrp_dbm = valid_rsrp(i16::from_le_bytes([nr[0], nr[1]]));
            out.nr_snr_db = valid_snr_tenths(i16::from_le_bytes([nr[2], nr[3]]));
        }
    }
    if let Some(ext) = msg.tlv(0x18) {
        if ext.len() >= 2 {
            out.nr_rsrq_db = valid_rsrq_i16(i16::from_le_bytes([ext[0], ext[1]]));
        }
    }
    out
}

pub fn get_signal_info(nas: &Client) -> Result<Option<SignalInfo>, Error> {
    match nas.call(Message::request(GET_SIGNAL_INFO), TIMEOUT) {
        Ok(reply) => Ok(Some(parse_signal_info(&reply))),
        Err(Error::Qmi(ERR_INFO_UNAVAILABLE)) => Ok(None),
        Err(e) => Err(e),
    }
}

// ---------------------------------------------------------------------------
// Get Cell Location Info (0x0043)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteNeighborCell {
    pub pci: u16,
    pub rsrq_raw: i16,
    pub rsrp_raw: i16,
    pub rssi_raw: i16,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteCellInfo {
    pub idle: bool,
    pub mcc: String,
    pub mnc: String,
    pub tac: u16,
    pub global_cell_id: u32,
    pub earfcn: u16,
    pub pci: u16,
    pub neighbors: Vec<LteNeighborCell>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Nr5gCellInfo {
    pub mcc: String,
    pub mnc: String,
    pub tac: u32,
    pub global_cell_id: u64,
    pub pci: u16,
    pub arfcn: Option<u32>,
    pub rsrq_raw: i16,
    pub rsrp_raw: i16,
    pub snr_raw: i16,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UmtsCellInfo {
    pub cell_id: u16,
    pub mcc: String,
    pub mnc: String,
    pub lac: u16,
    pub uarfcn: u16,
    pub psc: u16,
    pub rscp: i16,
    pub ecio: i16,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GeranCellInfo {
    pub cell_id: u32,
    pub mcc: String,
    pub mnc: String,
    pub lac: u16,
    pub arfcn: u16,
    pub bsic: u8,
    pub rx_level: u16,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CellLocationInfo {
    pub geran: Option<GeranCellInfo>,
    pub umts: Option<UmtsCellInfo>,
    pub lte: Option<LteCellInfo>,
    pub lte_timing_advance: Option<u32>,
    pub nr5g_arfcn: Option<u32>,
    pub nr5g: Option<Nr5gCellInfo>,
}

pub fn parse_cell_location_info(msg: &Message) -> CellLocationInfo {
    let mut out = CellLocationInfo::default();

    if let Some(g) = msg.tlv(0x10) {
        if g.len() >= 18 {
            let cell_id = u32::from_le_bytes(g[0..4].try_into().unwrap());
            let (mcc, mnc) = decode_bcd_plmn(&[g[4], g[5], g[6]]);
            let lac = u16::from_le_bytes([g[7], g[8]]);
            let arfcn = u16::from_le_bytes([g[9], g[10]]);
            let bsic = g[11];
            let rx_level = u16::from_le_bytes([g[16], g[17]]);
            out.geran = Some(GeranCellInfo {
                cell_id,
                mcc,
                mnc,
                lac,
                arfcn,
                bsic,
                rx_level,
            });
        }
    }

    if let Some(u) = msg.tlv(0x11) {
        if u.len() >= 15 {
            let cell_id = u16::from_le_bytes([u[0], u[1]]);
            let (mcc, mnc) = decode_bcd_plmn(&[u[2], u[3], u[4]]);
            let lac = u16::from_le_bytes([u[5], u[6]]);
            let uarfcn = u16::from_le_bytes([u[7], u[8]]);
            let psc = u16::from_le_bytes([u[9], u[10]]);
            let rscp = i16::from_le_bytes([u[11], u[12]]);
            let ecio = i16::from_le_bytes([u[13], u[14]]);
            out.umts = Some(UmtsCellInfo {
                cell_id,
                mcc,
                mnc,
                lac,
                uarfcn,
                psc,
                rscp,
                ecio,
            });
        }
    }

    if let Some(l) = msg.tlv(0x13) {
        if l.len() >= 19 {
            let idle = l[0] != 0;
            let (mcc, mnc) = decode_bcd_plmn(&[l[1], l[2], l[3]]);
            let tac = u16::from_le_bytes([l[4], l[5]]);
            let global_cell_id = u32::from_le_bytes(l[6..10].try_into().unwrap());
            let earfcn = u16::from_le_bytes([l[10], l[11]]);
            let pci = u16::from_le_bytes([l[12], l[13]]);
            let n_cells = l[18] as usize;
            let mut neighbors = Vec::new();
            for i in 0..n_cells {
                let off = 19 + i * 10;
                if off + 10 > l.len() {
                    break;
                }
                neighbors.push(LteNeighborCell {
                    pci: u16::from_le_bytes([l[off], l[off + 1]]),
                    rsrq_raw: i16::from_le_bytes([l[off + 2], l[off + 3]]),
                    rsrp_raw: i16::from_le_bytes([l[off + 4], l[off + 5]]),
                    rssi_raw: i16::from_le_bytes([l[off + 6], l[off + 7]]),
                });
            }
            out.lte = Some(LteCellInfo {
                idle,
                mcc,
                mnc,
                tac,
                global_cell_id,
                earfcn,
                pci,
                neighbors,
            });
        }
    }

    if let Some(ta) = msg.tlv(0x1e) {
        if ta.len() == 4 {
            out.lte_timing_advance = Some(u32::from_le_bytes(ta.try_into().unwrap()));
        }
    }

    if let Some(arfcn) = msg.tlv(0x2e) {
        if arfcn.len() == 4 {
            out.nr5g_arfcn = Some(u32::from_le_bytes(arfcn.try_into().unwrap()));
        }
    }

    if let Some(nr) = msg.tlv(0x2f) {
        if nr.len() >= 22 {
            let (mcc, mnc) = decode_bcd_plmn(&[nr[0], nr[1], nr[2]]);
            let tac = ((nr[3] as u32) << 16) | ((nr[4] as u32) << 8) | (nr[5] as u32);
            let global_cell_id = u64::from_le_bytes(nr[6..14].try_into().unwrap());
            let pci = u16::from_le_bytes([nr[14], nr[15]]);
            let rsrq_raw = i16::from_le_bytes([nr[16], nr[17]]);
            let rsrp_raw = i16::from_le_bytes([nr[18], nr[19]]);
            let snr_raw = i16::from_le_bytes([nr[20], nr[21]]);
            out.nr5g = Some(Nr5gCellInfo {
                mcc,
                mnc,
                tac,
                global_cell_id,
                pci,
                arfcn: out.nr5g_arfcn,
                rsrq_raw,
                rsrp_raw,
                snr_raw,
            });
        }
    }

    out
}

pub fn get_cell_location_info(nas: &Client) -> Result<Option<CellLocationInfo>, Error> {
    match nas.call(Message::request(GET_CELL_LOCATION_INFO), TIMEOUT) {
        Ok(reply) => Ok(Some(parse_cell_location_info(&reply))),
        Err(Error::Qmi(ERR_INFO_UNAVAILABLE)) => Ok(None),
        Err(e) => Err(e),
    }
}

// ---------------------------------------------------------------------------
// Get / Set System Selection Preference (0x0034 / 0x0033)
// ---------------------------------------------------------------------------

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SelectionPreferences {
    /// TLV 0x11 (Get & Set): RAT mode bitmask.
    pub mode_pref: Option<u16>,
    /// TLV 0x12 (Get & Set): legacy band preference mask.
    pub band_pref: Option<u64>,
    /// TLV 0x15 (Get & Set): LTE band mask (bands 1..=64).
    pub lte_band_pref: Option<u64>,
    /// Get TLV 0x23 / Set TLV 0x24: Extended LTE band mask (bands 1..=256).
    pub ext_lte_band_pref: Option<[u64; 4]>,
    /// Get TLV 0x2C / Set TLV 0x2F: NR5G SA band mask (bands 1..=512).
    pub nr5g_sa_band_pref: Option<[u64; 8]>,
    /// Get TLV 0x2D / Set TLV 0x30: NR5G NSA band mask (bands 1..=512).
    pub nr5g_nsa_band_pref: Option<[u64; 8]>,
    /// TLV 0x18 (Get & Set): Service domain preference.
    pub service_domain: Option<u32>,
    /// Get TLV 0x1F / Set TLV 0x21: Usage setting.
    pub usage_setting: Option<u32>,
    /// Get TLV 0x20 / Set TLV 0x23: Voice domain preference.
    pub voice_domain: Option<u32>,
    /// Get TLV 0x22: Disabled RAT modes.
    pub disabled_modes: Option<u16>,
}

impl SelectionPreferences {
    /// Effective LTE band list (prefers Extended LTE 0x23 if present, else TLV 0x15).
    pub fn lte_bands(&self) -> Vec<u16> {
        if let Some(ext) = self.ext_lte_band_pref {
            mask_words_to_bands(&ext)
        } else if let Some(m64) = self.lte_band_pref {
            mask64_to_bands(m64)
        } else {
            Vec::new()
        }
    }

    pub fn effective_lte_mask(&self) -> [u64; 4] {
        if let Some(ext) = self.ext_lte_band_pref {
            ext
        } else if let Some(m64) = self.lte_band_pref {
            [m64, 0, 0, 0]
        } else {
            [0; 4]
        }
    }

    pub fn nr5g_sa_bands(&self) -> Vec<u16> {
        self.nr5g_sa_band_pref
            .as_ref()
            .map(mask_words_to_bands)
            .unwrap_or_default()
    }

    pub fn nr5g_nsa_bands(&self) -> Vec<u16> {
        self.nr5g_nsa_band_pref
            .as_ref()
            .map(mask_words_to_bands)
            .unwrap_or_default()
    }

    pub fn mode_description(&self) -> String {
        self.mode_pref
            .map(rat_mode::describe)
            .unwrap_or_else(|| "Unset".to_owned())
    }

    pub fn nr_mode_description(&self) -> &'static str {
        match (&self.nr5g_sa_band_pref, &self.nr5g_nsa_band_pref) {
            (Some(sa), Some(nsa)) => NrMode::detect(sa, nsa),
            _ => "Unknown",
        }
    }
}

pub fn parse_selection_preferences(msg: &Message) -> SelectionPreferences {
    let u16_tlv = |t| match msg.tlv(t) {
        Some(&[a, b]) => Some(u16::from_le_bytes([a, b])),
        _ => None,
    };
    let u32_tlv = |t| match msg.tlv(t) {
        Some(&[a, b, c, d]) => Some(u32::from_le_bytes([a, b, c, d])),
        _ => None,
    };
    let u64_tlv = |t| match msg.tlv(t) {
        Some(b) if b.len() == 8 => Some(u64::from_le_bytes(b.try_into().unwrap())),
        _ => None,
    };
    SelectionPreferences {
        mode_pref: u16_tlv(0x11),
        band_pref: u64_tlv(0x12),
        lte_band_pref: u64_tlv(0x15),
        ext_lte_band_pref: msg.tlv(0x23).and_then(decode_mask_le::<4>),
        nr5g_sa_band_pref: msg.tlv(0x2c).and_then(decode_mask_le::<8>),
        nr5g_nsa_band_pref: msg.tlv(0x2d).and_then(decode_mask_le::<8>),
        service_domain: u32_tlv(0x18),
        usage_setting: u32_tlv(0x1f),
        voice_domain: u32_tlv(0x20),
        disabled_modes: u16_tlv(0x22),
    }
}

/// Builder for NAS Set System Selection Preference (0x0033).
/// `permanent` defaults to `false` (TLV 0x17 = 0x00, power-cycle safe mode).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SelectionUpdate {
    pub mode_pref: Option<u16>,
    pub band_pref: Option<u64>,
    pub ext_lte_band_pref: Option<[u64; 4]>,
    pub nr5g_sa_band_pref: Option<[u64; 8]>,
    pub nr5g_nsa_band_pref: Option<[u64; 8]>,
    pub service_domain: Option<u32>,
    pub usage_setting: Option<u32>,
    pub voice_domain: Option<u32>,
    /// `false` -> `CHANGE_POWER_CYCLE` (0x00), `true` -> `CHANGE_PERMANENT` (0x01).
    pub permanent: bool,
}

impl SelectionUpdate {
    pub fn with_lte_bands(mut self, bands: &[u16]) -> Self {
        self.ext_lte_band_pref = Some(bands_to_mask_words::<4>(bands));
        self
    }

    pub fn with_nr_sa_bands(mut self, bands: &[u16]) -> Self {
        self.nr5g_sa_band_pref = Some(bands_to_mask_words::<8>(bands));
        self
    }

    pub fn with_nr_nsa_bands(mut self, bands: &[u16]) -> Self {
        self.nr5g_nsa_band_pref = Some(bands_to_mask_words::<8>(bands));
        self
    }

    pub fn change_duration_byte(&self) -> u8 {
        if self.permanent {
            CHANGE_PERMANENT
        } else {
            CHANGE_POWER_CYCLE
        }
    }

    /// Encode into a NAS Set System Selection Preference (0x0033) QMI request.
    /// Always includes TLV 0x17 (defaulting to 0x00 power-cycle safe mode).
    pub fn to_message(&self) -> Message {
        let mut msg = Message::request(SET_SYSTEM_SELECTION_PREFERENCE)
            .with(0x17, [self.change_duration_byte()]);
        if let Some(m) = self.mode_pref {
            msg = msg.with(0x11, m.to_le_bytes());
        }
        if let Some(b) = self.band_pref {
            msg = msg.with(0x12, b.to_le_bytes());
        }
        if let Some(lte) = self.ext_lte_band_pref {
            // Set both legacy 64-bit mask (0x15) and extended 256-bit mask (0x24).
            msg = msg.with(0x15, lte[0].to_le_bytes());
            msg = msg.with(0x24, encode_mask_le(&lte));
        }
        if let Some(sa) = self.nr5g_sa_band_pref {
            msg = msg.with(0x2f, encode_mask_le(&sa));
        }
        if let Some(nsa) = self.nr5g_nsa_band_pref {
            msg = msg.with(0x30, encode_mask_le(&nsa));
        }
        if let Some(sd) = self.service_domain {
            msg = msg.with(0x18, sd.to_le_bytes());
        }
        if let Some(u) = self.usage_setting {
            msg = msg.with(0x21, u.to_le_bytes());
        }
        if let Some(v) = self.voice_domain {
            msg = msg.with(0x23, v.to_le_bytes());
        }
        msg
    }
}

pub fn get_selection_preferences(nas: &Client) -> Result<SelectionPreferences, Error> {
    let reply = nas.call(Message::request(GET_SYSTEM_SELECTION_PREFERENCE), TIMEOUT)?;
    Ok(parse_selection_preferences(&reply))
}

pub fn set_selection_preferences(nas: &Client, update: &SelectionUpdate) -> Result<(), Error> {
    nas.call(update.to_message(), TIMEOUT).map(drop)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_serving_system_and_plmn_names() {
        let mut plmn = vec![460u16.to_le_bytes()[0], 460u16.to_le_bytes()[1], 11, 0, 2, b'C', b'T'];
        let msg = Message::response(1, GET_SERVING_SYSTEM)
            .with_ok_result()
            .with(0x01, [1, 1, 1, 2, 2, RADIO_LTE, RADIO_5GNR])
            .with(0x10, [1])
            .with(0x12, plmn.split_off(0));
        let s = parse_serving_system(&msg).unwrap();
        assert!(s.registered());
        assert_eq!(s.technology(), Technology::G5);
        assert_eq!(s.roaming, Some(false));
        assert_eq!(s.mcc, Some(460));
        assert_eq!(s.mnc, Some(11));
        assert_eq!(s.operator_name.as_deref(), Some("China Telecom"));
        assert_eq!(radio_names(&s.radios), "LTE, NR5G");
    }

    #[test]
    fn parses_bcd_plmn() {
        // MCC 460, MNC 00 -> [0x64, 0xf0, 0x00]
        assert_eq!(decode_bcd_plmn(&[0x64, 0xf0, 0x00]), ("460".into(), "00".into()));
        // MCC 310, MNC 410 -> [0x13, 0x00, 0x14]
        assert_eq!(decode_bcd_plmn(&[0x13, 0x00, 0x14]), ("310".into(), "410".into()));
    }

    #[test]
    fn distinguishes_all_nr5g_and_dcnr_states() {
        let lte = ServingSystem {
            registration: 1,
            cs_attach: 1,
            ps_attach: 1,
            selected_network: 2,
            radios: vec![RADIO_LTE],
            roaming: Some(false),
            mcc: None,
            mnc: None,
            operator_name: None,
        };
        let nr = ServingSystem { radios: vec![RADIO_5GNR], ..lte.clone() };

        let si_offered = parse_system_info(&Message::response(1, GET_SYSTEM_INFO).with(0x4e, [1]).with(0x4f, [0]).with(0x27, 1u32.to_le_bytes()));
        assert_eq!(si_offered.effective_nr5g(&lte), (Technology::G5, Nr5gState::NsaOfferedUnrestricted));
        assert_eq!(si_offered.sim_reject_state, Some(1));

        let si_dcnr_unk = parse_system_info(&Message::response(1, GET_SYSTEM_INFO).with(0x4e, [1]));
        assert_eq!(si_dcnr_unk.effective_nr5g(&lte), (Technology::G5, Nr5gState::NsaOfferedDcnrUnknown));

        let si_restricted = parse_system_info(&Message::response(1, GET_SYSTEM_INFO).with(0x4e, [1]).with(0x4f, [1]));
        assert_eq!(si_restricted.effective_nr5g(&lte), (Technology::G4, Nr5gState::NsaOfferedDcnrRestricted));

        let si_no_nr = parse_system_info(&Message::response(1, GET_SYSTEM_INFO).with(0x4e, [0]));
        assert_eq!(si_no_nr.effective_nr5g(&lte), (Technology::G4, Nr5gState::NotOffered));

        let si_unknown = parse_system_info(&Message::response(1, GET_SYSTEM_INFO));
        assert_eq!(si_unknown.effective_nr5g(&lte), (Technology::G4, Nr5gState::Unknown));

        assert_eq!(si_no_nr.effective_nr5g(&nr), (Technology::G5, Nr5gState::Serving));
    }

    #[test]
    fn parses_rf_band_info_extended_and_bandwidth() {
        let mut ext = vec![2u8];
        // NR n78 (269), arfcn 633984
        ext.push(RADIO_5GNR);
        ext.extend_from_slice(&269u16.to_le_bytes());
        ext.extend_from_slice(&633984u32.to_le_bytes());
        // LTE B41 (149), earfcn 40620
        ext.push(RADIO_LTE);
        ext.extend_from_slice(&149u16.to_le_bytes());
        ext.extend_from_slice(&40620u32.to_le_bytes());

        let mut bwl = vec![2u8];
        bwl.push(RADIO_5GNR);
        bwl.extend_from_slice(&17u32.to_le_bytes()); // NR 100 MHz
        bwl.push(RADIO_LTE);
        bwl.extend_from_slice(&5u32.to_le_bytes()); // 20 MHz

        let msg = Message::response(1, GET_RF_BAND_INFO)
            .with_ok_result()
            .with(0x11, ext)
            .with(0x12, bwl);
        let bands = parse_rf_band_info(&msg).unwrap();
        assert_eq!(bands.len(), 2);
        assert_eq!(bands[0].band_name, "NR n78");
        assert_eq!(bands[0].channel, 633984);
        assert_eq!(bands[0].bandwidth_name(), "NR 100 MHz");
        assert_eq!(bands[1].band_name, "LTE B41");
        assert_eq!(bands[1].bandwidth_name(), "20 MHz");
    }

    #[test]
    fn parses_signal_info_and_filters_sentinels() {
        let mut nr = Vec::new();
        nr.extend_from_slice(&(-92i16).to_le_bytes());
        nr.extend_from_slice(&(185i16).to_le_bytes()); // 18.5 dB
        let mut lte = vec![(-70i8) as u8, (-9i8) as u8];
        lte.extend_from_slice(&(-105i16).to_le_bytes());
        lte.extend_from_slice(&(120i16).to_le_bytes()); // 12.0 dB

        let msg = Message::response(1, GET_SIGNAL_INFO)
            .with_ok_result()
            .with(0x14, lte)
            .with(0x17, nr)
            .with(0x18, (-11i16).to_le_bytes());
        let sig = parse_signal_info(&msg);
        assert_eq!(sig.nr_rsrp_dbm, Some(-92));
        assert_eq!(sig.nr_snr_db, Some(18.5));
        assert_eq!(sig.nr_rsrq_db, Some(-11));
        assert_eq!(sig.lte_rsrp_dbm, Some(-105));
        assert_eq!(sig.lte_rsrq_db, Some(-9));
        assert_eq!(sig.lte_snr_db, Some(12.0));
        assert_eq!(sig.percent(), Some(100));

        // -32768 (0x8000) sentinel must be filtered out.
        let sentinel = Message::response(2, GET_SIGNAL_INFO)
            .with_ok_result()
            .with(0x17, [0x00, 0x80, 0x00, 0x80])
            .with(0x18, [0x00, 0x80]);
        let s2 = parse_signal_info(&sentinel);
        assert_eq!(s2.nr_rsrp_dbm, None);
        assert_eq!(s2.nr_snr_db, None);
        assert_eq!(s2.nr_rsrq_db, None);
        assert_eq!(s2.percent(), None);
    }

    #[test]
    fn parses_cell_location_info_nr_and_lte() {
        let mut lte = Vec::new();
        lte.push(0); // connected
        lte.extend_from_slice(&[0x64, 0xf0, 0x10]); // 460-01
        lte.extend_from_slice(&12345u16.to_le_bytes()); // TAC
        lte.extend_from_slice(&0x0012_3456u32.to_le_bytes()); // GCI
        lte.extend_from_slice(&1650u16.to_le_bytes()); // EARFCN
        lte.extend_from_slice(&321u16.to_le_bytes()); // PCI
        lte.extend_from_slice(&[5, 0, 0, 0]); // thresholds
        lte.push(1); // 1 neighbor
        lte.extend_from_slice(&322u16.to_le_bytes());
        lte.extend_from_slice(&(-115i16).to_le_bytes());
        lte.extend_from_slice(&(-980i16).to_le_bytes());
        lte.extend_from_slice(&(-700i16).to_le_bytes());
        lte.extend_from_slice(&(10i16).to_le_bytes());

        let mut nr = Vec::new();
        nr.extend_from_slice(&[0x64, 0xf0, 0x00]); // 460-00
        nr.extend_from_slice(&[0x01, 0x02, 0x03]); // TAC
        nr.extend_from_slice(&0x1122_3344_55u64.to_le_bytes()); // GCI
        nr.extend_from_slice(&444u16.to_le_bytes()); // PCI
        nr.extend_from_slice(&(-110i16).to_le_bytes()); // RSRQ
        nr.extend_from_slice(&(-890i16).to_le_bytes()); // RSRP
        nr.extend_from_slice(&(160i16).to_le_bytes()); // SNR

        let msg = Message::response(1, GET_CELL_LOCATION_INFO)
            .with_ok_result()
            .with(0x13, lte)
            .with(0x1e, 42u32.to_le_bytes())
            .with(0x2e, 633984u32.to_le_bytes())
            .with(0x2f, nr);
        let cli = parse_cell_location_info(&msg);
        let l = cli.lte.unwrap();
        assert_eq!(l.mcc, "460");
        assert_eq!(l.mnc, "01");
        assert_eq!(l.tac, 12345);
        assert_eq!(l.global_cell_id, 0x0012_3456);
        assert_eq!(l.earfcn, 1650);
        assert_eq!(l.pci, 321);
        assert_eq!(l.neighbors.len(), 1);
        assert_eq!(l.neighbors[0].pci, 322);
        assert_eq!(cli.lte_timing_advance, Some(42));

        let n = cli.nr5g.unwrap();
        assert_eq!(n.mcc, "460");
        assert_eq!(n.mnc, "00");
        assert_eq!(n.tac, 0x010203);
        assert_eq!(n.global_cell_id, 0x1122_3344_55);
        assert_eq!(n.pci, 444);
        assert_eq!(n.arfcn, Some(633984));
    }

    #[test]
    fn ssp_get_and_set_use_exact_libqmi_tlv_ids() {
        let lte_mask = bands_to_mask_words::<4>(&[1, 3, 41, 66]);
        let sa_mask = bands_to_mask_words::<8>(&[1, 28, 78]);
        let nsa_mask = bands_to_mask_words::<8>(&[41, 78]);

        // Get SSP uses 0x23/0x2c/0x2d/0x1f/0x20.
        let get_msg = Message::response(1, GET_SYSTEM_SELECTION_PREFERENCE)
            .with_ok_result()
            .with(0x11, rat_mode::NR5G_LTE.to_le_bytes())
            .with(0x12, 0x55u64.to_le_bytes())
            .with(0x15, lte_mask[0].to_le_bytes())
            .with(0x18, SERVICE_DOMAIN_CS_PS.to_le_bytes())
            .with(0x1f, USAGE_DATA_CENTRIC.to_le_bytes())
            .with(0x20, VOICE_PS_PREFERRED.to_le_bytes())
            .with(0x23, encode_mask_le(&lte_mask))
            .with(0x2c, encode_mask_le(&sa_mask))
            .with(0x2d, encode_mask_le(&nsa_mask));
        let prefs = parse_selection_preferences(&get_msg);
        assert_eq!(prefs.mode_pref, Some(rat_mode::NR5G_LTE));
        assert_eq!(prefs.band_pref, Some(0x55));
        assert_eq!(prefs.lte_bands(), vec![1, 3, 41, 66]);
        assert_eq!(prefs.nr5g_sa_bands(), vec![1, 28, 78]);
        assert_eq!(prefs.nr5g_nsa_bands(), vec![41, 78]);
        assert_eq!(prefs.service_domain, Some(SERVICE_DOMAIN_CS_PS));
        assert_eq!(prefs.usage_setting, Some(USAGE_DATA_CENTRIC));
        assert_eq!(prefs.voice_domain, Some(VOICE_PS_PREFERRED));
        assert_eq!(prefs.nr_mode_description(), "SA + NSA");

        // Set SSP uses 0x24/0x2f/0x30/0x21/0x23 and defaults 0x17 to 0x00 (power-cycle).
        let upd = SelectionUpdate {
            mode_pref: Some(rat_mode::NR5G_LTE),
            band_pref: Some(0x55),
            ext_lte_band_pref: Some(lte_mask),
            nr5g_sa_band_pref: Some(sa_mask),
            nr5g_nsa_band_pref: Some(nsa_mask),
            service_domain: Some(SERVICE_DOMAIN_CS_PS),
            usage_setting: Some(USAGE_DATA_CENTRIC),
            voice_domain: Some(VOICE_PS_PREFERRED),
            permanent: false,
        };
        let set_msg = upd.to_message();
        assert_eq!(set_msg.id, SET_SYSTEM_SELECTION_PREFERENCE);
        assert_eq!(set_msg.tlv(0x17), Some(&[CHANGE_POWER_CYCLE][..]));
        assert_eq!(set_msg.tlv(0x11), Some(&rat_mode::NR5G_LTE.to_le_bytes()[..]));
        assert_eq!(set_msg.tlv(0x12), Some(&0x55u64.to_le_bytes()[..]));
        assert_eq!(set_msg.tlv(0x15), Some(&lte_mask[0].to_le_bytes()[..]));
        assert_eq!(set_msg.tlv(0x24), Some(encode_mask_le(&lte_mask).as_slice()));
        assert_eq!(set_msg.tlv(0x2f), Some(encode_mask_le(&sa_mask).as_slice()));
        assert_eq!(set_msg.tlv(0x30), Some(encode_mask_le(&nsa_mask).as_slice()));
        assert_eq!(set_msg.tlv(0x18), Some(&SERVICE_DOMAIN_CS_PS.to_le_bytes()[..]));
        assert_eq!(set_msg.tlv(0x21), Some(&USAGE_DATA_CENTRIC.to_le_bytes()[..]));
        assert_eq!(set_msg.tlv(0x23), Some(&VOICE_PS_PREFERRED.to_le_bytes()[..]));

        let perm = SelectionUpdate { permanent: true, ..upd };
        assert_eq!(perm.to_message().tlv(0x17), Some(&[CHANGE_PERMANENT][..]));
    }

    #[test]
    fn parses_same_rat_ca_bandwidths_without_duplication() {
        let mut ext = vec![2u8];
        ext.push(RADIO_5GNR);
        ext.extend_from_slice(&269u16.to_le_bytes()); // n78
        ext.extend_from_slice(&633984u32.to_le_bytes());
        ext.push(RADIO_5GNR);
        ext.extend_from_slice(&257u16.to_le_bytes()); // n28
        ext.extend_from_slice(&155570u32.to_le_bytes());

        let mut bwl = vec![2u8];
        bwl.push(RADIO_5GNR);
        bwl.extend_from_slice(&17u32.to_le_bytes()); // NR 100 MHz
        bwl.push(RADIO_5GNR);
        bwl.extend_from_slice(&9u32.to_le_bytes()); // NR 20 MHz

        let msg = Message::response(1, GET_RF_BAND_INFO)
            .with_ok_result()
            .with(0x11, ext)
            .with(0x12, bwl);
        let bands = parse_rf_band_info(&msg).unwrap();
        assert_eq!(bands.len(), 2);
        assert_eq!(bands[0].bandwidth_name(), "NR 100 MHz");
        assert_eq!(bands[1].bandwidth_name(), "NR 20 MHz");

        let summary = summarize_carriers(&bands);
        assert!(summary.is_ca());
        assert_eq!(summary.count, 2);
        assert!((summary.total_mhz - 120.0).abs() < 0.01);
        assert_eq!(summary.format_en(), "CA: 2 carriers, total 120 MHz");
        assert!(summary.format_zh().contains("120 MHz"));
        assert!(summary.format_zh().contains("2"));

        // Single BW entry for 2 same-RAT carriers must NOT double-count.
        let mut ext2 = vec![2u8];
        ext2.push(RADIO_5GNR);
        ext2.extend_from_slice(&269u16.to_le_bytes());
        ext2.extend_from_slice(&633984u32.to_le_bytes());
        ext2.push(RADIO_5GNR);
        ext2.extend_from_slice(&257u16.to_le_bytes());
        ext2.extend_from_slice(&155570u32.to_le_bytes());
        let mut bwl1 = vec![1u8];
        bwl1.push(RADIO_5GNR);
        bwl1.extend_from_slice(&17u32.to_le_bytes());
        let msg_partial = Message::response(2, GET_RF_BAND_INFO)
            .with_ok_result()
            .with(0x11, ext2)
            .with(0x12, bwl1);
        let bands_partial = parse_rf_band_info(&msg_partial).unwrap();
        assert_eq!(bands_partial[0].bandwidth_mhz(), Some(100.0));
        assert_eq!(bands_partial[1].bandwidth_mhz(), None);
        let sum_partial = summarize_carriers(&bands_partial);
        assert_eq!(sum_partial.format_en(), "CA: 2 carriers, 100 MHz known (1 unknown)");

        // Single carrier summary.
        let single = summarize_carriers(&bands_partial[..1]);
        assert!(!single.is_ca());
        assert_eq!(single.format_en(), "Single carrier, 100 MHz");
        assert_eq!(summarize_carriers(&[]).format_en(), "No active carriers");
    }

    #[test]
    fn parses_lte_cphy_ca_info_multi_and_legacy() {
        let mut pcell = Vec::new();
        pcell.extend_from_slice(&321u16.to_le_bytes()); // PCI
        pcell.extend_from_slice(&1650u16.to_le_bytes()); // RX CH
        pcell.extend_from_slice(&5u32.to_le_bytes()); // 20 MHz
        pcell.extend_from_slice(&122u16.to_le_bytes()); // LTE B3

        let mut scells = vec![2u8];
        // SCell #1: LTE B1, 15 MHz, Activated
        scells.extend_from_slice(&100u16.to_le_bytes());
        scells.extend_from_slice(&100u16.to_le_bytes());
        scells.extend_from_slice(&4u32.to_le_bytes());
        scells.extend_from_slice(&120u16.to_le_bytes());
        scells.extend_from_slice(&SCELL_STATE_ACTIVATED.to_le_bytes());
        scells.push(1);
        // SCell #2: LTE B41, 20 MHz, Deactivated
        scells.extend_from_slice(&202u16.to_le_bytes());
        scells.extend_from_slice(&40620u16.to_le_bytes());
        scells.extend_from_slice(&5u32.to_le_bytes());
        scells.extend_from_slice(&149u16.to_le_bytes());
        scells.extend_from_slice(&SCELL_STATE_DEACTIVATED.to_le_bytes());
        scells.push(2);

        let msg = Message::response(1, GET_LTE_CPHY_CA_INFO)
            .with_ok_result()
            .with(0x11, 5u32.to_le_bytes())
            .with(0x13, pcell)
            .with(0x15, scells);
        let ca = parse_lte_cphy_ca_info(&msg).unwrap();
        assert_eq!(ca.dl_bandwidth, Some(5));
        let p = ca.pcell.unwrap();
        assert_eq!(p.band_name, "LTE B3");
        assert_eq!(p.pci, 321);
        assert_eq!(p.bandwidth_name(), "20 MHz");
        assert_eq!(ca.scells.len(), 2);
        assert_eq!(ca.scells[0].band_name, "LTE B1");
        assert_eq!(scell_state_name(ca.scells[0].state), "Activated");
        assert_eq!(ca.scells[1].index, 2);
        assert_eq!(scell_state_name(ca.scells[1].state), "Deactivated");

        // Legacy TLV 0x12 + 0x14 fallback.
        let mut s1 = Vec::new();
        s1.extend_from_slice(&55u16.to_le_bytes());
        s1.extend_from_slice(&300u16.to_le_bytes());
        s1.extend_from_slice(&3u32.to_le_bytes()); // 10 MHz
        s1.extend_from_slice(&126u16.to_le_bytes()); // LTE B7
        s1.extend_from_slice(&SCELL_STATE_DECONFIGURED.to_le_bytes());
        let leg = Message::response(2, GET_LTE_CPHY_CA_INFO)
            .with_ok_result()
            .with(0x12, s1)
            .with(0x14, [3u8]);
        let ca_leg = parse_lte_cphy_ca_info(&leg).unwrap();
        assert_eq!(ca_leg.scells.len(), 1);
        assert_eq!(ca_leg.scells[0].index, 3);
        assert_eq!(ca_leg.scells[0].band_name, "LTE B7");
        assert_eq!(ca_leg.scells[0].bandwidth_name(), "10 MHz");

        // Truncated TLV 0x13 must fail cleanly.
        let bad = Message::response(3, GET_LTE_CPHY_CA_INFO)
            .with_ok_result()
            .with(0x13, [1, 2, 3]);
        assert!(matches!(parse_lte_cphy_ca_info(&bad), Err(Error::Malformed(_))));
    }
}
