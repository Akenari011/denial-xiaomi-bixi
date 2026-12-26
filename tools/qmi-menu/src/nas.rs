//! QMI NAS (0x03): Serving System (0x0024), System Info (0x004D), RF Band Info (0x0031),
//! Signal Info (0x004F), Cell Location Info (0x0043), PHY Channel Info (0x0148), and
//! Get/Set System Selection Preference (0x0034 / 0x0033).

use std::time::Duration;

use crate::bands::{
    active_band_name, bands_to_mask_words, decode_mask_le, dl_bandwidth_mhz, dl_bandwidth_name,
    encode_mask_le, format_mhz, mask64_to_bands, mask_words_to_bands, rat_mode, NrMode,
};
use crate::qmi::{
    summarize_tlvs, Client, Error, Message, ERR_INFO_UNAVAILABLE, ERR_INVALID_ARG,
    ERR_MALFORMED_MSG, ERR_NO_NETWORK_FOUND, ERR_NOT_SUPPORTED,
};

/// Verified upstream libqmi ID for NAS Get RF Band Information (0x0066 does not exist in libqmi).
pub const GET_RF_BAND_INFO: u16 = 0x0031;
pub const SET_SYSTEM_SELECTION_PREFERENCE: u16 = 0x0033;
pub const GET_SYSTEM_SELECTION_PREFERENCE: u16 = 0x0034;
pub const NETWORK_SCAN: u16 = 0x0021;
pub const GET_CELL_LOCATION_INFO: u16 = 0x0043;
pub const BIND_SUBSCRIPTION: u16 = 0x0045;
pub const GET_SERVING_SYSTEM: u16 = 0x0024;
pub const GET_SYSTEM_INFO: u16 = 0x004d;
pub const GET_SIGNAL_INFO: u16 = 0x004f;
pub const GET_LTE_CPHY_CA_INFO: u16 = 0x00ac;
pub const GET_LTE_CELL_LOCK: u16 = 0x00d7;
pub const SET_LTE_CELL_LOCK: u16 = 0x00d8;
pub const SET_NR_CELL_LOCK: u16 = 0x010e;
pub const GET_NR_CELL_LOCK: u16 = 0x010f;
pub const GET_ARFCN_LIST: u16 = 0x00d2;
pub const GET_PHY_CHANNEL_INFO: u16 = 0x0148;

pub const NRCELL_TYPE_PCI: u32 = 0;
pub const NRCELL_TYPE_ARFCN: u32 = 1;
pub const NRCELL_TYPE_NONE: u32 = 2;
pub const NRCELL_TYPE_MULTI: u32 = 3;
pub const NRCELL_TYPE_GNB: u32 = 4;

// QMI NAS Bind Subscription (0x0045): TLV 0x01 is 1-byte enum (0 = primary, 1 = secondary).
pub const SUBSCRIPTION_PRIMARY: u8 = 0;
pub const SUBSCRIPTION_SECONDARY: u8 = 1;

const TIMEOUT: Duration = Duration::from_secs(8);
/// NAS Network Scan (0x0021) can take tens of seconds on NR/LTE discovery.
const NETWORK_SCAN_TIMEOUT: Duration = Duration::from_secs(60);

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

pub fn nas_service_status_name(v: u8) -> &'static str {
    match v {
        0 => "None",
        1 => "Limited",
        2 => "Available",
        3 => "Limited Regional",
        4 => "Power Save",
        _ => "Unknown",
    }
}

pub fn nas_service_domain_name(v: u8) -> &'static str {
    match v {
        0 => "None",
        1 => "CS",
        2 => "PS",
        3 => "CS+PS",
        4 => "Camped",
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

/// Build a NAS Bind Subscription (0x0045) request (TLV 0x01 = 0 primary / 1 secondary).
pub fn bind_subscription_request(subscription: u8) -> Message {
    Message::request(BIND_SUBSCRIPTION).with(0x01, [subscription])
}

/// Bind a NAS client to the requested subscription enum (0 = SIM 1, 1 = SIM 2).
pub fn bind_subscription(nas: &Client, subscription: u8) -> Result<(), Error> {
    nas.call(bind_subscription_request(subscription), TIMEOUT)
        .map(drop)
}

/// Bind a NAS client to SIM slot `1` (primary=0) or `2` (secondary=1).
pub fn bind_subscription_for_slot(nas: &Client, slot: u8) -> Result<(), Error> {
    let sub = match slot {
        1 => SUBSCRIPTION_PRIMARY,
        2 => SUBSCRIPTION_SECONDARY,
        _ => return Err(Error::InvalidInput(format!("SIM slot must be 1 or 2, got {slot}"))),
    };
    bind_subscription(nas, sub)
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
    /// TLV 0x1C: 3GPP LAC.
    pub lac: Option<u16>,
    /// TLV 0x1D: 3GPP Cell ID.
    pub cell_id: Option<u32>,
    /// TLV 0x24: LTE Tracking Area Code.
    pub lte_tac: Option<u16>,
    /// TLV 0x21: Detailed service status.
    pub service_status: Option<u8>,
    /// TLV 0x21: Detailed service capability (domain).
    pub service_capability: Option<u8>,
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
    let lac = msg.tlv(0x1c).and_then(|b| (b.len() == 2).then(|| u16::from_le_bytes([b[0], b[1]])));
    let cell_id = msg.tlv(0x1d).and_then(|b| (b.len() == 4).then(|| u32::from_le_bytes(b.try_into().unwrap())));
    let lte_tac = msg.tlv(0x24).and_then(|b| (b.len() == 2).then(|| u16::from_le_bytes([b[0], b[1]])));
    let (service_status, service_capability) = match msg.tlv(0x21) {
        Some(b) if b.len() >= 2 => (Some(b[0]), Some(b[1])),
        _ => (None, None),
    };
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
        lac,
        cell_id,
        lte_tac,
        service_status,
        service_capability,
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

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RatSystemInfo {
    pub service_status: Option<u8>,
    pub true_service_status: Option<u8>,
    pub domain: Option<u8>,
    pub service_capability: Option<u8>,
    pub roaming: Option<u8>,
    pub forbidden: Option<bool>,
    pub lac: Option<u16>,
    pub cell_id: Option<u32>,
    pub tac: Option<u32>,
    pub mcc: Option<String>,
    pub mnc: Option<String>,
    pub reject_cause: Option<u8>,
}

fn parse_ascii_3(bytes: &[u8]) -> Option<String> {
    let s = std::str::from_utf8(bytes).ok()?.trim_end_matches('\0').trim();
    (!s.is_empty() && s.is_ascii()).then(|| s.to_owned())
}

fn parse_rat_sys_info_v2(status_tlv: Option<&[u8]>, info_tlv: Option<&[u8]>, nr_tac_tlv: Option<&[u8]>) -> Option<RatSystemInfo> {
    if status_tlv.is_none() && info_tlv.is_none() && nr_tac_tlv.is_none() {
        return None;
    }
    let mut r = RatSystemInfo::default();
    if let Some(st) = status_tlv {
        if st.len() >= 2 {
            r.service_status = Some(st[0]);
            r.true_service_status = Some(st[1]);
        }
    }
    if let Some(b) = info_tlv {
        if b.len() >= 2 {
            if b[0] != 0 { r.domain = Some(b[1]); }
        }
        if b.len() >= 4 {
            if b[2] != 0 { r.service_capability = Some(b[3]); }
        }
        if b.len() >= 6 {
            if b[4] != 0 { r.roaming = Some(b[5]); }
        }
        if b.len() >= 8 {
            if b[6] != 0 { r.forbidden = Some(b[7] != 0); }
        }
        if b.len() >= 11 {
            if b[8] != 0 { r.lac = Some(u16::from_le_bytes([b[9], b[10]])); }
        }
        if b.len() >= 16 {
            if b[11] != 0 { r.cell_id = Some(u32::from_le_bytes(b[12..16].try_into().unwrap())); }
        }
        if b.len() >= 19 {
            if b[16] != 0 { r.reject_cause = Some(b[18]); }
        }
        if b.len() >= 26 {
            if b[19] != 0 {
                r.mcc = parse_ascii_3(&b[20..23]);
                r.mnc = parse_ascii_3(&b[23..26]);
            }
        }
        if b.len() >= 29 {
            if b[26] != 0 {
                r.tac = Some(u16::from_le_bytes([b[27], b[28]]) as u32);
            }
        }
    }
    // 24-bit NR5G TAC TLV 0x50 (big-endian 3 bytes, overrides 16-bit TAC when present).
    if let Some(t) = nr_tac_tlv {
        if t.len() == 3 {
            r.tac = Some(((t[0] as u32) << 16) | ((t[1] as u32) << 8) | (t[2] as u32));
        }
    }
    Some(r)
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SystemInfo {
    pub nr5g_avail: Option<u8>,
    pub dcnr_restricted: Option<u8>,
    pub sim_reject_state: Option<u32>,
    /// LTE System Info v2 (TLV 0x14 / 0x19).
    pub lte_sys: Option<RatSystemInfo>,
    /// NR5G System Info (TLV 0x4A / 0x4B / 0x50).
    pub nr5g_sys: Option<RatSystemInfo>,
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
    let lte_sys = parse_rat_sys_info_v2(msg.tlv(0x14), msg.tlv(0x19), None);
    let nr5g_sys = parse_rat_sys_info_v2(msg.tlv(0x4a), msg.tlv(0x4b), msg.tlv(0x50));
    SystemInfo {
        nr5g_avail,
        dcnr_restricted,
        sim_reject_state,
        lte_sys,
        nr5g_sys,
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

/// 3GPP TS 38.104 Table 5.4.2.1-1: convert NR-ARFCN to center frequency in MHz.
pub fn nr_arfcn_to_mhz(arfcn: u32) -> Option<f64> {
    match arfcn {
        0..=599_999 => Some(f64::from(arfcn) * 0.005),
        600_000..=2_016_666 => Some(3000.0 + f64::from(arfcn - 600_000) * 0.015),
        2_016_667..=3_279_165 => Some(24250.08 + f64::from(arfcn - 2_016_667) * 0.060),
        _ => None,
    }
}

/// Infer the common NR5G operating band label from downlink center frequency (MHz).
pub fn infer_nr_band(freq_mhz: f64) -> &'static str {
    if (3300.0..=3800.0).contains(&freq_mhz) {
        "n78"
    } else if (3800.0..=4200.0).contains(&freq_mhz) {
        "n77"
    } else if (4400.0..=5000.0).contains(&freq_mhz) {
        "n79"
    } else if (2496.0..=2690.0).contains(&freq_mhz) {
        "n41"
    } else if (2300.0..=2400.0).contains(&freq_mhz) {
        "n40"
    } else if (2110.0..=2170.0).contains(&freq_mhz) {
        "n1"
    } else if (1805.0..=1880.0).contains(&freq_mhz) {
        "n3"
    } else if (1930.0..=1990.0).contains(&freq_mhz) {
        "n2"
    } else if (1880.0..=1920.0).contains(&freq_mhz) {
        "n39"
    } else if (758.0..=803.0).contains(&freq_mhz) {
        "n28"
    } else if (728.0..=746.0).contains(&freq_mhz) {
        "n12"
    } else if (869.0..=894.0).contains(&freq_mhz) {
        "n5"
    } else if (925.0..=960.0).contains(&freq_mhz) {
        "n8"
    } else if (1427.0..=1518.0).contains(&freq_mhz) {
        "n75"
    } else if (24250.0..=27500.0).contains(&freq_mhz) {
        "n258"
    } else if (27500.0..=28350.0).contains(&freq_mhz) {
        "n261"
    } else if (37000.0..=40000.0).contains(&freq_mhz) {
        "n260"
    } else {
        "NR"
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
// Get ARFCN List (0x00D2) - NR-CA serving frequencies, NR RRC, NR neighbors
// Wire layout verified against Fronsipswu/qcom-band-menu NasDecode.kt.
// ---------------------------------------------------------------------------

pub fn nr_rrc_state_name(state: i32) -> &'static str {
    match state {
        0 => "Idle",
        1 => "Connected",
        2 => "Inactive",
        _ => "Unknown",
    }
}

pub fn lte_rrc_state_name(state: i32) -> &'static str {
    match state {
        0 => "Null",
        1 => "Idle (any cell)",
        2 => "Idle",
        3 => "Connecting",
        4 => "Connected",
        5 => "Releasing",
        6 => "Inactive",
        7 => "Idle (not camped)",
        8 => "Suspended",
        9 => "IRAT to LTE",
        _ => "Unknown",
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ArfcnList {
    /// TLV 0x19: LTE RRC state.
    pub lte_rrc: Option<i32>,
    /// TLV 0x1B: NR5G RRC state (0 Idle, 1 Connected, 2 Inactive).
    pub nr_rrc: Option<i32>,
    /// TLV 0x1C: Serving NR5G ARFCNs; len >= 2 indicates NR-CA.
    pub nr_serving: Option<Vec<u32>>,
    /// TLV 0x1D: Neighbor NR5G ARFCNs (frequency only, no PCI/RSRP).
    pub nr_neighbor: Option<Vec<u32>>,
}

impl ArfcnList {
    pub fn is_empty(&self) -> bool {
        self.lte_rrc.is_none()
            && self.nr_rrc.is_none()
            && self.nr_serving.as_ref().map_or(true, |v| v.is_empty())
            && self.nr_neighbor.as_ref().map_or(true, |v| v.is_empty())
    }

    pub fn nr_ca_count(&self) -> usize {
        self.nr_serving.as_ref().map_or(0, |v| v.len())
    }
}

fn parse_u32_list_tlv(buf: &[u8]) -> Result<Vec<u32>, Error> {
    if buf.is_empty() {
        return Ok(Vec::new());
    }
    let count = buf[0] as usize;
    if buf.len() < 1 + count * 4 {
        return Err(Error::Malformed("truncated ARFCN list TLV"));
    }
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let off = 1 + i * 4;
        out.push(u32::from_le_bytes(buf[off..off + 4].try_into().unwrap()));
    }
    Ok(out)
}

pub fn parse_arfcn_list(msg: &Message) -> Result<ArfcnList, Error> {
    let i32_tlv = |t: u8| match msg.tlv(t) {
        Some(b) if b.len() == 4 => Some(i32::from_le_bytes(b.try_into().unwrap())),
        _ => None,
    };
    let nr_serving = match msg.tlv(0x1c) {
        Some(b) => Some(parse_u32_list_tlv(b)?),
        None => None,
    };
    let nr_neighbor = match msg.tlv(0x1d) {
        Some(b) => Some(parse_u32_list_tlv(b)?),
        None => None,
    };
    Ok(ArfcnList {
        lte_rrc: i32_tlv(0x19),
        nr_rrc: i32_tlv(0x1b),
        nr_serving,
        nr_neighbor,
    })
}

/// Optional query for NR/LTE ARFCN list and RRC states (0x00D2).
/// Returns `Ok(None)` when unavailable or unsupported.
pub fn get_arfcn_list(nas: &Client) -> Result<Option<ArfcnList>, Error> {
    match nas.call(Message::request(GET_ARFCN_LIST), TIMEOUT) {
        Ok(reply) => {
            let list = parse_arfcn_list(&reply)?;
            if list.is_empty() {
                Ok(None)
            } else {
                Ok(Some(list))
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

impl LteNeighborCell {
    /// RSRQ in dB (QMI 0x0043 reports tenths).
    pub fn rsrq_db(&self) -> f32 {
        self.rsrq_raw as f32 / 10.0
    }

    /// RSRP in dBm (QMI 0x0043 reports tenths).
    pub fn rsrp_dbm(&self) -> f32 {
        self.rsrp_raw as f32 / 10.0
    }

    /// RSSI in dBm (QMI 0x0043 reports tenths).
    pub fn rssi_dbm(&self) -> f32 {
        self.rssi_raw as f32 / 10.0
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteNeighborGsmCell {
    pub arfcn: u16,
    pub bsic: u8,
    pub rssi_raw: i16,
}

impl LteNeighborGsmCell {
    /// RSSI in dBm (QMI 0x0043 reports tenths).
    pub fn rssi_dbm(&self) -> f32 {
        self.rssi_raw as f32 / 10.0
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteNeighborWcdmaCell {
    pub uarfcn: u16,
    pub psc: u16,
    pub rscp_raw: i16,
    pub ecio_raw: i16,
}

impl LteNeighborWcdmaCell {
    /// CPICH RSCP in dBm (QMI 0x0043 reports tenths).
    pub fn rscp_dbm(&self) -> f32 {
        self.rscp_raw as f32 / 10.0
    }

    /// CPICH Ec/No in dB (QMI 0x0043 reports tenths).
    pub fn ecio_db(&self) -> f32 {
        self.ecio_raw as f32 / 10.0
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteInterFreqGroup {
    pub earfcn: u32,
    pub cells: Vec<LteNeighborCell>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LteCellInfo {
    pub idle: bool,
    pub mcc: String,
    pub mnc: String,
    pub tac: u16,
    pub global_cell_id: u32,
    pub earfcn: u32,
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

impl Nr5gCellInfo {
    /// RSRQ in dB (QMI 0x0043 reports tenths).
    pub fn rsrq_db(&self) -> f32 {
        self.rsrq_raw as f32 / 10.0
    }

    /// RSRP in dBm (QMI 0x0043 reports tenths).
    pub fn rsrp_dbm(&self) -> f32 {
        self.rsrp_raw as f32 / 10.0
    }

    /// SNR in dB (QMI 0x0043 reports tenths).
    pub fn snr_db(&self) -> f32 {
        self.snr_raw as f32 / 10.0
    }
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
    pub lte_inter_freq: Vec<LteInterFreqGroup>,
    /// Verified QMI 0x0043 TLV 0x15 (LTE Info Neighboring GSM).
    pub lte_neighbor_gsm: Vec<LteNeighborGsmCell>,
    /// Verified QMI 0x0043 TLV 0x16 (LTE Info Neighboring WCDMA).
    pub lte_neighbor_wcdma: Vec<LteNeighborWcdmaCell>,
    pub lte_timing_advance: Option<u32>,
    pub nr5g_arfcn: Option<u32>,
    pub nr5g: Option<Nr5gCellInfo>,
    /// Pure-ASCII `tag:len` layout of the 0x0043 response for spotting vendor NR TLVs.
    pub raw_tlvs: String,
}

pub fn parse_cell_location_info(msg: &Message) -> CellLocationInfo {
    let raw_tlvs = msg
        .tlvs()
        .map(|(t, v)| format!("{t:#04x}:{}", v.len()))
        .collect::<Vec<_>>()
        .join(",");
    let mut out = CellLocationInfo {
        raw_tlvs,
        ..CellLocationInfo::default()
    };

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
            let mut earfcn = u16::from_le_bytes([l[10], l[11]]) as u32;
            if let Some(ext) = msg.tlv(0x27) {
                if ext.len() == 4 {
                    earfcn = u32::from_le_bytes(ext.try_into().unwrap());
                }
            }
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

    if let Some(inter) = msg.tlv(0x14) {
        if inter.len() >= 2 {
            let n_freqs = inter[1] as usize;
            let ext_earfcns: Option<Vec<u32>> = msg.tlv(0x28).and_then(|e| {
                if e.len() < 1 + n_freqs * 4 || e[0] as usize != n_freqs {
                    return None;
                }
                Some(
                    (0..n_freqs)
                        .map(|i| u32::from_le_bytes(e[1 + i * 4..1 + (i + 1) * 4].try_into().unwrap()))
                        .collect(),
                )
            });
            let mut pos = 2usize;
            for fi in 0..n_freqs {
                if pos + 6 > inter.len() {
                    break;
                }
                let mut earfcn = u16::from_le_bytes([inter[pos], inter[pos + 1]]) as u32;
                if let Some(ref exts) = ext_earfcns {
                    earfcn = exts[fi];
                }
                let n_cells = inter[pos + 5] as usize;
                pos += 6;
                let mut cells = Vec::new();
                for _ in 0..n_cells {
                    if pos + 10 > inter.len() {
                        break;
                    }
                    cells.push(LteNeighborCell {
                        pci: u16::from_le_bytes([inter[pos], inter[pos + 1]]),
                        rsrq_raw: i16::from_le_bytes([inter[pos + 2], inter[pos + 3]]),
                        rsrp_raw: i16::from_le_bytes([inter[pos + 4], inter[pos + 5]]),
                        rssi_raw: i16::from_le_bytes([inter[pos + 6], inter[pos + 7]]),
                    });
                    pos += 10;
                }
                out.lte_inter_freq.push(LteInterFreqGroup { earfcn, cells });
            }
        }
    }

    // TLV 0x15: LTE Info Neighboring GSM (upstream libqmi qmi-service-nas.json).
    if let Some(gsm) = msg.tlv(0x15) {
        if gsm.len() >= 2 {
            let n_freqs = gsm[1] as usize;
            let mut pos = 2usize;
            for _ in 0..n_freqs {
                if pos + 5 > gsm.len() {
                    break;
                }
                let n_cells = gsm[pos + 4] as usize;
                pos += 5;
                for _ in 0..n_cells {
                    if pos + 9 > gsm.len() {
                        break;
                    }
                    out.lte_neighbor_gsm.push(LteNeighborGsmCell {
                        arfcn: u16::from_le_bytes([gsm[pos], gsm[pos + 1]]),
                        bsic: gsm[pos + 4],
                        rssi_raw: i16::from_le_bytes([gsm[pos + 5], gsm[pos + 6]]),
                    });
                    pos += 9;
                }
            }
        }
    }

    // TLV 0x16: LTE Info Neighboring WCDMA (upstream libqmi qmi-service-nas.json).
    if let Some(wcdma) = msg.tlv(0x16) {
        if wcdma.len() >= 2 {
            let n_freqs = wcdma[1] as usize;
            let mut pos = 2usize;
            for _ in 0..n_freqs {
                if pos + 8 > wcdma.len() {
                    break;
                }
                let uarfcn = u16::from_le_bytes([wcdma[pos], wcdma[pos + 1]]);
                let n_cells = wcdma[pos + 7] as usize;
                pos += 8;
                for _ in 0..n_cells {
                    if pos + 8 > wcdma.len() {
                        break;
                    }
                    out.lte_neighbor_wcdma.push(LteNeighborWcdmaCell {
                        uarfcn,
                        psc: u16::from_le_bytes([wcdma[pos], wcdma[pos + 1]]),
                        rscp_raw: i16::from_le_bytes([wcdma[pos + 2], wcdma[pos + 3]]),
                        ecio_raw: i16::from_le_bytes([wcdma[pos + 4], wcdma[pos + 5]]),
                    });
                    pos += 8;
                }
            }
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
// Get PHY Channel Info (0x0148) - 5G NR idle-state PCI / bandwidth fallback
// ---------------------------------------------------------------------------

/// Maximum 3GPP NR physical cell identity (NR PCI range 0..=1007; LTE is 0..=503).
pub const MAX_NR_PCI: u32 = 1007;

/// Serving physical-channel identifiers reported by NAS Get PHY Channel Info (0x0148).
/// Unlike 0x0043 (Cell Location Info), this command still answers OK in 5G SA RRC Idle.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct PhyChannelInfo {
    /// TLV 0x10: active radio interface (e.g. 12 = NR5G).
    pub radio: Option<u8>,
    /// TLV 0x11 bytes 0..4: physical cell ID, validated to the NR range 0..=1007.
    pub pci: Option<u16>,
    /// TLV 0x11 bytes 4..8: `QmiNasDLBandwidth` enum (17 = NR 100 MHz).
    pub bw_code: Option<u32>,
    /// TLV 0x13: extra 16-bit field reported by the modem (e.g. 269 = NR band n78).
    pub extra_u16: Option<u16>,
}

impl PhyChannelInfo {
    /// Human-readable bandwidth name for `bw_code` (e.g. `NR 100 MHz`).
    pub fn bandwidth_name(&self) -> Option<&'static str> {
        self.bw_code.map(dl_bandwidth_name)
    }
}

pub fn parse_phy_channel_info(msg: &Message) -> PhyChannelInfo {
    let mut out = PhyChannelInfo::default();
    if let Some(r) = msg.tlv(0x10) {
        if let Some(&radio) = r.first() {
            out.radio = Some(radio);
        }
    }
    if let Some(ch) = msg.tlv(0x11) {
        if ch.len() >= 4 {
            let pci_raw = u32::from_le_bytes(ch[0..4].try_into().unwrap());
            // Reject out-of-range values instead of displaying garbage.
            if pci_raw <= MAX_NR_PCI {
                out.pci = Some(pci_raw as u16);
            }
        }
        if ch.len() >= 8 {
            out.bw_code = Some(u32::from_le_bytes(ch[4..8].try_into().unwrap()));
        }
    }
    if let Some(e) = msg.tlv(0x13) {
        if e.len() >= 2 {
            out.extra_u16 = Some(u16::from_le_bytes([e[0], e[1]]));
        }
    }
    out
}

/// Query NAS Get PHY Channel Info (0x0148). Read-only; returns `Ok(None)` when the
/// modem reports the information as unavailable, unsupported, or no network found.
pub fn get_phy_channel_info(nas: &Client) -> Result<Option<PhyChannelInfo>, Error> {
    match nas.call(Message::request(GET_PHY_CHANNEL_INFO), TIMEOUT) {
        Ok(reply) => Ok(Some(parse_phy_channel_info(&reply))),
        Err(Error::Qmi(ERR_INFO_UNAVAILABLE | ERR_NOT_SUPPORTED | ERR_NO_NETWORK_FOUND)) => {
            Ok(None)
        }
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

    fn with_lte_band_tlv_mode(msg: Message, lte: [u64; 4], force_ext: bool) -> Message {
        // Qualcomm modems reject requests carrying BOTH legacy TLV 0x15 and
        // extended TLV 0x24 together (per qcom-band-menu.c). Use 0x24 alone
        // when any band > 64 is set or when the modem supports extended LTE masks
        // (so clearing bands > 64 zeroes the upper 192 bits).
        let has_high = lte[1] != 0 || lte[2] != 0 || lte[3] != 0;
        if has_high || force_ext {
            msg.with(0x24, encode_mask_le(&lte))
        } else {
            msg.with(0x15, lte[0].to_le_bytes())
        }
    }

    fn with_lte_band_tlv(msg: Message, lte: [u64; 4]) -> Message {
        Self::with_lte_band_tlv_mode(msg, lte, false)
    }

    /// Encode into a single NAS Set System Selection Preference (0x0033) QMI request.
    /// Always includes TLV 0x17 (defaulting to 0x00 power-cycle safe mode) and never
    /// emits TLV 0x15 and TLV 0x24 together.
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
            msg = Self::with_lte_band_tlv(msg, lte);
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

    /// Split an update into incremental 0x0033 requests matching qcom-band-menu.c:
    /// each band family is sent separately with TLV 0x17 (duration), avoiding
    /// firmware rejections on combined multi-mask SET requests.
    pub fn to_incremental_messages(&self) -> Vec<(&'static str, Message)> {
        self.to_incremental_messages_mode(false)
    }

    pub fn to_incremental_messages_mode(&self, prefer_ext_lte: bool) -> Vec<(&'static str, Message)> {
        let dur = self.change_duration_byte();
        let base = || {
            Message::request(SET_SYSTEM_SELECTION_PREFERENCE).with(0x17, [dur])
        };
        let mut steps = Vec::new();
        if let Some(m) = self.mode_pref {
            steps.push(("mode", base().with(0x11, m.to_le_bytes())));
        }
        if self.service_domain.is_some() || self.usage_setting.is_some() || self.voice_domain.is_some() {
            let mut msg = base();
            if let Some(sd) = self.service_domain {
                msg = msg.with(0x18, sd.to_le_bytes());
            }
            if let Some(u) = self.usage_setting {
                msg = msg.with(0x21, u.to_le_bytes());
            }
            if let Some(v) = self.voice_domain {
                msg = msg.with(0x23, v.to_le_bytes());
            }
            steps.push(("domain/voice", msg));
        }
        if let Some(b) = self.band_pref {
            steps.push(("legacy-bands", base().with(0x12, b.to_le_bytes())));
        }
        if let Some(lte) = self.ext_lte_band_pref {
            steps.push(("lte-bands", Self::with_lte_band_tlv_mode(base(), lte, prefer_ext_lte)));
        }
        if let Some(sa) = self.nr5g_sa_band_pref {
            steps.push(("nr-sa-bands", base().with(0x2f, encode_mask_le(&sa))));
        }
        if let Some(nsa) = self.nr5g_nsa_band_pref {
            steps.push(("nr-nsa-bands", base().with(0x30, encode_mask_le(&nsa))));
        }
        steps
    }
}

pub fn get_selection_preferences(nas: &Client) -> Result<SelectionPreferences, Error> {
    let reply = nas.call(Message::request(GET_SYSTEM_SELECTION_PREFERENCE), TIMEOUT)?;
    Ok(parse_selection_preferences(&reply))
}

pub fn set_selection_preferences(nas: &Client, update: &SelectionUpdate) -> Result<(), Error> {
    set_selection_preferences_ext(nas, update, false)
}

/// Apply incremental 0x0033 requests. Tolerates `ERR_NO_EFFECT (0x001a)` so
/// unchanged fields never abort subsequent band/RAT steps. When `prefer_ext_lte`
/// is true and LTE bands fit in 1..=64, sends 0x24 first to clear upper bands
/// >64 and falls back to legacy 0x15 only if the modem rejects 0x24.
pub fn set_selection_preferences_ext(
    nas: &Client,
    update: &SelectionUpdate,
    prefer_ext_lte: bool,
) -> Result<(), Error> {
    let dur = update.change_duration_byte();
    let steps = update.to_incremental_messages_mode(prefer_ext_lte);
    for (step, msg) in steps {
        let sent_ext_lte = step == "lte-bands" && msg.tlv(0x24).is_some();
        let summary = summarize_tlvs(&msg);
        match nas.call(msg, TIMEOUT) {
            Ok(_) => {}
            Err(err) if err.is_no_effect() => {}
            Err(err)
                if sent_ext_lte
                    && matches!(err, Error::Qmi(ERR_NOT_SUPPORTED | ERR_INVALID_ARG | ERR_MALFORMED_MSG)) =>
            {
                if let Some(lte) = update.ext_lte_band_pref {
                    if lte[1] == 0 && lte[2] == 0 && lte[3] == 0 {
                        let fallback = Message::request(SET_SYSTEM_SELECTION_PREFERENCE)
                            .with(0x17, [dur])
                            .with(0x15, lte[0].to_le_bytes());
                        let fb_summary = summarize_tlvs(&fallback);
                        match nas.call(fallback, TIMEOUT) {
                            Ok(_) => {}
                            Err(e) if e.is_no_effect() => {}
                            Err(e) => return Err(e.with_context(format!("step=lte-bands-fallback {fb_summary}"))),
                        }
                        continue;
                    }
                }
                return Err(err.with_context(format!("step={step} {summary}")));
            }
            Err(err) => return Err(err.with_context(format!("step={step} {summary}"))),
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Network Scan (0x0021) and Network Selection Preference (SSP TLV 0x16 / 0x1A)
// Wire layouts verified against libqmi qmi-service-nas.json / qmi-enums-nas.h.
// ---------------------------------------------------------------------------

/// Network status bit flags in Network Scan output TLV 0x10 (`QmiNasNetworkStatus`).
pub const NETWORK_STATUS_CURRENT_SERVING: u8 = 0x01;
pub const NETWORK_STATUS_AVAILABLE: u8 = 0x02;
pub const NETWORK_STATUS_HOME: u8 = 0x04;
pub const NETWORK_STATUS_ROAMING: u8 = 0x08;
pub const NETWORK_STATUS_FORBIDDEN: u8 = 0x10;
pub const NETWORK_STATUS_NOT_FORBIDDEN: u8 = 0x20;
pub const NETWORK_STATUS_PREFERRED: u8 = 0x40;

/// Network Scan request TLV 0x10 network type mask values.
pub const SCAN_TYPE_LTE: u8 = 0x04;
pub const SCAN_TYPE_NR: u8 = 0x40;
pub const SCAN_TYPE_AUTO_RETRY: u8 = 0x44;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PlmnScanRat {
    Auto,
    Nr,
    Lte,
}

impl PlmnScanRat {
    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "auto" => Some(Self::Auto),
            "nr" | "5g" | "nr5g" => Some(Self::Nr),
            "lte" | "4g" => Some(Self::Lte),
            _ => None,
        }
    }

    pub fn network_type(self) -> u8 {
        match self {
            Self::Auto | Self::Lte => SCAN_TYPE_LTE,
            Self::Nr => SCAN_TYPE_NR,
        }
    }

    pub fn retry_network_type(self) -> Option<u8> {
        match self {
            Self::Auto => Some(SCAN_TYPE_AUTO_RETRY),
            Self::Nr | Self::Lte => None,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            Self::Auto => "auto",
            Self::Nr => "nr",
            Self::Lte => "lte",
        }
    }
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ScannedPlmn {
    pub mcc: u16,
    pub mnc: u16,
    pub pcs: bool,
    pub current: bool,
    pub home: bool,
    pub roaming: bool,
    pub forbidden: bool,
    pub preferred: bool,
    pub has_5g: bool,
    pub has_4g: bool,
    pub desc: String,
}

impl ScannedPlmn {
    pub fn mcc_str(&self) -> String {
        format!("{:03}", self.mcc)
    }

    pub fn mnc_str(&self) -> String {
        if self.pcs {
            format!("{:03}", self.mnc)
        } else {
            format!("{:02}", self.mnc)
        }
    }

    pub fn plmn_str(&self) -> String {
        format!("{}-{}", self.mcc_str(), self.mnc_str())
    }

    pub fn rat_label(&self) -> &'static str {
        match (self.has_5g, self.has_4g) {
            (true, false) => "5G",
            (false, true) => "4G",
            _ => "5G/4G",
        }
    }

    pub fn display_name(&self) -> String {
        if !self.desc.trim().is_empty() {
            return self.desc.trim().to_owned();
        }
        if self.mcc == 460 {
            return decode_plmn_name_ascii(self.mcc, self.mnc, &[]);
        }
        self.plmn_str()
    }

    fn status_flags_label(&self) -> String {
        let mut tags = Vec::new();
        if self.current {
            tags.push("current");
        }
        if self.home {
            tags.push("home");
        }
        if self.roaming {
            tags.push("roaming");
        }
        if self.forbidden {
            tags.push("forbidden");
        }
        if self.preferred {
            tags.push("preferred");
        }
        if tags.is_empty() {
            "available".to_owned()
        } else {
            tags.join(",")
        }
    }
}

/// Sort PLMNs: current serving -> non-forbidden -> home -> preferred -> MCC -> MNC.
pub fn sort_scanned_plmns(items: &mut [ScannedPlmn]) {
    items.sort_by(|a, b| {
        b.current
            .cmp(&a.current)
            .then(a.forbidden.cmp(&b.forbidden))
            .then(b.home.cmp(&a.home))
            .then(b.preferred.cmp(&a.preferred))
            .then(a.mcc.cmp(&b.mcc))
            .then(a.mnc.cmp(&b.mnc))
    });
}

struct TlvCursor<'a> {
    buf: &'a [u8],
    pos: usize,
}

impl<'a> TlvCursor<'a> {
    fn new(buf: &'a [u8]) -> Self {
        Self { buf, pos: 0 }
    }

    fn take(&mut self, n: usize) -> Option<&'a [u8]> {
        let end = self.pos.checked_add(n)?;
        if end > self.buf.len() {
            return None;
        }
        let slice = &self.buf[self.pos..end];
        self.pos = end;
        Some(slice)
    }

    fn u8(&mut self) -> Option<u8> {
        Some(self.take(1)?[0])
    }

    fn u16(&mut self) -> Option<u16> {
        let b = self.take(2)?;
        Some(u16::from_le_bytes([b[0], b[1]]))
    }
}

/// Parse NAS Network Scan response TLVs 0x10 (network info), 0x11 (RAT list),
/// and 0x12 (MNC PCS 3-digit include flag). Malformed tails are ignored safely.
pub fn parse_network_scan(msg: &Message) -> Vec<ScannedPlmn> {
    let mut items: Vec<ScannedPlmn> = Vec::new();

    if let Some(tlv) = msg.tlv(0x10) {
        let mut cur = TlvCursor::new(tlv);
        if let Some(count) = cur.u16() {
            for _ in 0..count {
                let (Some(mcc), Some(mnc), Some(status), Some(dlen)) =
                    (cur.u16(), cur.u16(), cur.u8(), cur.u8())
                else {
                    break;
                };
                let Some(desc_bytes) = cur.take(dlen as usize) else {
                    break;
                };
                if mcc == 0 {
                    continue;
                }
                let desc = String::from_utf8_lossy(desc_bytes)
                    .trim_matches('\0')
                    .trim()
                    .to_owned();
                if let Some(existing) = items.iter_mut().find(|it| it.mcc == mcc && it.mnc == mnc) {
                    existing.current |= status & NETWORK_STATUS_CURRENT_SERVING != 0;
                    existing.home |= status & NETWORK_STATUS_HOME != 0;
                    existing.roaming |= status & NETWORK_STATUS_ROAMING != 0;
                    existing.forbidden |= status & NETWORK_STATUS_FORBIDDEN != 0;
                    existing.preferred |= status & NETWORK_STATUS_PREFERRED != 0;
                    if existing.desc.is_empty() && !desc.is_empty() {
                        existing.desc = desc;
                    }
                } else {
                    items.push(ScannedPlmn {
                        mcc,
                        mnc,
                        pcs: mnc >= 100,
                        current: status & NETWORK_STATUS_CURRENT_SERVING != 0,
                        home: status & NETWORK_STATUS_HOME != 0,
                        roaming: status & NETWORK_STATUS_ROAMING != 0,
                        forbidden: status & NETWORK_STATUS_FORBIDDEN != 0,
                        preferred: status & NETWORK_STATUS_PREFERRED != 0,
                        has_5g: false,
                        has_4g: false,
                        desc,
                    });
                }
            }
        }
    }

    if let Some(tlv) = msg.tlv(0x12) {
        let mut cur = TlvCursor::new(tlv);
        if let Some(count) = cur.u16() {
            for _ in 0..count {
                let (Some(mcc), Some(mnc), Some(inc)) = (cur.u16(), cur.u16(), cur.u8()) else {
                    break;
                };
                for item in items.iter_mut().filter(|it| it.mcc == mcc && it.mnc == mnc) {
                    item.pcs = inc != 0 || item.mnc >= 100;
                }
            }
        }
    }

    if let Some(tlv) = msg.tlv(0x11) {
        let mut cur = TlvCursor::new(tlv);
        if let Some(count) = cur.u16() {
            for _ in 0..count {
                let (Some(mcc), Some(mnc), Some(radio)) = (cur.u16(), cur.u16(), cur.u8()) else {
                    break;
                };
                for item in items.iter_mut().filter(|it| it.mcc == mcc && it.mnc == mnc) {
                    if radio == RADIO_5GNR {
                        item.has_5g = true;
                    } else if radio == RADIO_LTE {
                        item.has_4g = true;
                    }
                }
            }
        }
    }

    sort_scanned_plmns(&mut items);
    items
}

/// Run NAS Network Scan (0x0021) with a 60s per-request timeout. `Auto` sends
/// 0x04 first and retries with 0x44 on empty result or failure.
pub fn network_scan(nas: &Client, rat: PlmnScanRat) -> Result<Vec<ScannedPlmn>, Error> {
    let first = nas.call(
        Message::request(NETWORK_SCAN).with(0x10, [rat.network_type()]),
        NETWORK_SCAN_TIMEOUT,
    );
    let first_items = match &first {
        Ok(reply) => parse_network_scan(reply),
        Err(_) => Vec::new(),
    };
    if !first_items.is_empty() {
        return Ok(first_items);
    }
    match rat.retry_network_type() {
        Some(retry_mask) => {
            let reply = nas.call(
                Message::request(NETWORK_SCAN).with(0x10, [retry_mask]),
                NETWORK_SCAN_TIMEOUT,
            )?;
            Ok(parse_network_scan(&reply))
        }
        None => match first {
            Ok(_) => Ok(first_items),
            Err(e) => Err(e),
        },
    }
}

/// Network selection preference for NAS Set SSP TLV 0x16 (mode 0 = auto, 1 = manual).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NetworkSelection {
    Auto,
    Manual { mcc: u16, mnc: u16, mnc_len: u8 },
}

impl NetworkSelection {
    pub fn parse(mode: &str, mcc: Option<&str>, mnc: Option<&str>) -> Result<Self, Error> {
        match mode.trim().to_ascii_lowercase().as_str() {
            "auto" | "automatic" => {
                if mcc.is_some() || mnc.is_some() {
                    return Err(Error::InvalidInput(
                        "plmn-select auto does not take <mcc> <mnc>".to_owned(),
                    ));
                }
                Ok(Self::Auto)
            }
            "manual" => {
                let mcc_s = mcc.ok_or_else(|| {
                    Error::InvalidInput("plmn-select manual requires <mcc> <mnc>".to_owned())
                })?;
                let mnc_s = mnc.ok_or_else(|| {
                    Error::InvalidInput("plmn-select manual requires <mcc> <mnc>".to_owned())
                })?;
                if mcc_s.len() != 3 || !mcc_s.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(Error::InvalidInput(format!(
                        "MCC must be exactly 3 digits, got '{mcc_s}'"
                    )));
                }
                if !(1..=3).contains(&mnc_s.len()) || !mnc_s.bytes().all(|b| b.is_ascii_digit()) {
                    return Err(Error::InvalidInput(format!(
                        "MNC must be 1..=3 digits, got '{mnc_s}'"
                    )));
                }
                let mcc_num = mcc_s.parse::<u16>().unwrap_or(0);
                let mnc_num = mnc_s.parse::<u16>().unwrap_or(0);
                Ok(Self::Manual {
                    mcc: mcc_num,
                    mnc: mnc_num,
                    mnc_len: mnc_s.len() as u8,
                })
            }
            other => Err(Error::InvalidInput(format!(
                "unknown network selection mode '{other}' (use auto|manual)"
            ))),
        }
    }

    /// Encode NAS Set System Selection Preference (0x0033) request.
    /// Always includes TLV 0x17 duration (0x00 power-cycle default, 0x01 permanent).
    pub fn to_message(&self, permanent: bool) -> Message {
        let dur = if permanent { CHANGE_PERMANENT } else { CHANGE_POWER_CYCLE };
        let mut msg = Message::request(SET_SYSTEM_SELECTION_PREFERENCE).with(0x17, [dur]);
        match self {
            Self::Auto => {
                msg = msg.with(0x16, [0u8, 0, 0, 0, 0]);
            }
            Self::Manual { mcc, mnc, mnc_len } => {
                let mcc_b = mcc.to_le_bytes();
                let mnc_b = mnc.to_le_bytes();
                msg = msg
                    .with(0x16, [0x01, mcc_b[0], mcc_b[1], mnc_b[0], mnc_b[1]])
                    .with(0x1a, [u8::from(*mnc_len == 3)]);
            }
        }
        msg
    }
}

pub fn set_network_selection(
    nas: &Client,
    selection: &NetworkSelection,
    permanent: bool,
) -> Result<(), Error> {
    let msg = selection.to_message(permanent);
    let summary = summarize_tlvs(&msg);
    match nas.call(msg, TIMEOUT) {
        Ok(_) => Ok(()),
        Err(e) if e.is_no_effect() => Ok(()),
        Err(e) => Err(e.with_context(format!("step=network-selection {summary}"))),
    }
}

/// Return human-readable field mismatches between an update and read-back prefs.
pub fn selection_update_mismatches(update: &SelectionUpdate, actual: &SelectionPreferences) -> Vec<String> {
    let mut mismatches = Vec::new();
    if let Some(want_mode) = update.mode_pref {
        if actual.mode_pref != Some(want_mode) {
            mismatches.push(format!("mode={:?} (want {want_mode:#06x})", actual.mode_pref));
        }
    }
    if let Some(want_lte) = update.ext_lte_band_pref {
        if actual.effective_lte_mask() != want_lte {
            mismatches.push("LTE bands mismatch".to_owned());
        }
    }
    if let Some(want_sa) = update.nr5g_sa_band_pref {
        if actual.nr5g_sa_band_pref.unwrap_or([0; 8]) != want_sa {
            mismatches.push("NR-SA bands mismatch".to_owned());
        }
    }
    if let Some(want_nsa) = update.nr5g_nsa_band_pref {
        if actual.nr5g_nsa_band_pref.unwrap_or([0; 8]) != want_nsa {
            mismatches.push("NR-NSA bands mismatch".to_owned());
        }
    }
    mismatches
}

pub fn escape_json_string(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

pub fn format_network_scan_json(items: &[ScannedPlmn]) -> String {
    let mut out = format!("{{\"ok\":true,\"count\":{},\"items\":[", items.len());
    for (i, it) in items.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(&format!(
            "{{\"mcc\":\"{}\",\"mnc\":\"{}\",\"plmn\":\"{}\",\"name\":\"{}\",\"rat\":\"{}\",\"current\":{},\"home\":{},\"roaming\":{},\"forbidden\":{},\"preferred\":{}}}",
            it.mcc_str(),
            it.mnc_str(),
            it.plmn_str(),
            escape_json_string(&it.display_name()),
            it.rat_label(),
            it.current,
            it.home,
            it.roaming,
            it.forbidden,
            it.preferred
        ));
    }
    out.push_str("]}\n");
    out
}

pub fn format_network_scan_text(items: &[ScannedPlmn]) -> String {
    let mut out = format!("PLMN Scan    : {} network(s)\n", items.len());
    for it in items {
        out.push_str(&format!(
            "  {:<9}  {:<6}  {:<20}  {}\n",
            it.plmn_str(),
            it.rat_label(),
            it.display_name(),
            it.status_flags_label()
        ));
    }
    out
}

// ---------------------------------------------------------------------------
// LTE Cell Lock (0x00D7 / 0x00D8) and NR5G Cell Lock (0x010E / 0x010F)
// Wire layouts verified against Fronsipswu/qcom-band-menu qcom-bandlockd.
// ---------------------------------------------------------------------------

pub fn scs_enum_from_khz(khz: u32) -> Option<u32> {
    match khz {
        15 => Some(0),
        30 => Some(1),
        60 => Some(2),
        120 => Some(3),
        240 => Some(4),
        _ => None,
    }
}

pub fn scs_khz_from_enum(e: u32) -> Option<u32> {
    match e {
        0 => Some(15),
        1 => Some(30),
        2 => Some(60),
        3 => Some(120),
        4 => Some(240),
        _ => None,
    }
}

pub fn nr_cell_lock_type_name(t: u32) -> &'static str {
    match t {
        NRCELL_TYPE_PCI => "PCI",
        NRCELL_TYPE_ARFCN => "ARFCN",
        NRCELL_TYPE_NONE => "Unlocked",
        NRCELL_TYPE_MULTI => "Multi-PCI",
        NRCELL_TYPE_GNB => "gNodeB",
        _ => "Unknown",
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LteCellLockEntry {
    pub pci: u16,
    /// Reported by modem as u16 in GET 0x00D7 (even though SET 0x00D8 accepts u32).
    pub earfcn: u16,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct LteCellLockState {
    pub entries: Vec<LteCellLockEntry>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NrCellLockPci {
    pub pci: u16,
    pub scs_khz: Option<u32>,
    pub arfcn: u32,
    pub bands: Vec<u16>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct NrCellLockArfcn {
    pub arfcn: u32,
    pub scs_khz: Option<u32>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NrCellLockState {
    pub lock_type: u32,
    pub pci: Option<NrCellLockPci>,
    pub arfcns: Vec<NrCellLockArfcn>,
}

impl Default for NrCellLockState {
    fn default() -> Self {
        Self {
            lock_type: NRCELL_TYPE_NONE,
            pci: None,
            arfcns: Vec::new(),
        }
    }
}

/// Build LTE Cell Lock SET (0x00D8) request for a single `(earfcn, pci)`.
pub fn lte_cell_lock_request(earfcn: u32, pci: u16) -> Message {
    let mut val = Vec::with_capacity(7);
    val.push(1u8);
    val.extend_from_slice(&pci.to_le_bytes());
    val.extend_from_slice(&earfcn.to_le_bytes());
    Message::request(SET_LTE_CELL_LOCK)
        .with(0x01, val)
        .with(0x10, [1u8])
}

/// Build LTE Cell Lock clear request (0x00D8, count=0, apply=1).
pub fn lte_cell_lock_clear_request() -> Message {
    Message::request(SET_LTE_CELL_LOCK)
        .with(0x01, [0u8])
        .with(0x10, [1u8])
}

/// Build NR5G Cell Lock SET (0x010E) request for PCI + ARFCN + SCS + band (74-byte TLV 0x10).
pub fn nr_cell_lock_pci_request(
    arfcn: u32,
    pci: u16,
    scs_khz: u32,
    band: u16,
) -> Result<Message, Error> {
    let scs_enum = scs_enum_from_khz(scs_khz)
        .ok_or_else(|| Error::InvalidInput(format!("invalid NR SCS {scs_khz} kHz (use 15/30/60/120/240)")))?;
    if !(1..=512).contains(&band) {
        return Err(Error::InvalidInput(format!("invalid NR band n{band} (must be 1..=512)")));
    }
    let mask = bands_to_mask_words::<8>(&[band]);
    let mut pval = Vec::with_capacity(74);
    pval.extend_from_slice(&pci.to_le_bytes());
    pval.extend_from_slice(&scs_enum.to_le_bytes());
    pval.extend_from_slice(&arfcn.to_le_bytes());
    pval.extend_from_slice(&encode_mask_le(&mask));
    Ok(Message::request(SET_NR_CELL_LOCK)
        .with(0x01, NRCELL_TYPE_PCI.to_le_bytes())
        .with(0x10, pval))
}

/// Build NR5G Cell Lock SET (0x010E) request for ARFCN + SCS only (9-byte TLV 0x11).
pub fn nr_cell_lock_arfcn_request(arfcn: u32, scs_khz: u32) -> Result<Message, Error> {
    let scs_enum = scs_enum_from_khz(scs_khz)
        .ok_or_else(|| Error::InvalidInput(format!("invalid NR SCS {scs_khz} kHz (use 15/30/60/120/240)")))?;
    let mut aval = Vec::with_capacity(9);
    aval.push(1u8);
    aval.extend_from_slice(&arfcn.to_le_bytes());
    aval.extend_from_slice(&scs_enum.to_le_bytes());
    Ok(Message::request(SET_NR_CELL_LOCK)
        .with(0x01, NRCELL_TYPE_ARFCN.to_le_bytes())
        .with(0x11, aval))
}

/// Build NR5G Cell Lock clear request (0x010E, type=2 None).
pub fn nr_cell_lock_clear_request() -> Message {
    Message::request(SET_NR_CELL_LOCK).with(0x01, NRCELL_TYPE_NONE.to_le_bytes())
}

pub fn parse_lte_cell_lock(msg: &Message) -> LteCellLockState {
    let mut entries = Vec::new();
    if let Some(list) = msg.tlv(0x10) {
        if !list.is_empty() {
            let count = list[0] as usize;
            for i in 0..count {
                let off = 1 + i * 4;
                if off + 4 > list.len() {
                    break;
                }
                entries.push(LteCellLockEntry {
                    pci: u16::from_le_bytes([list[off], list[off + 1]]),
                    earfcn: u16::from_le_bytes([list[off + 2], list[off + 3]]),
                });
            }
        }
    }
    LteCellLockState { entries }
}

pub fn parse_nr_cell_lock(msg: &Message) -> NrCellLockState {
    let lock_type = match msg.tlv(0x10) {
        Some(b) if b.len() >= 4 => u32::from_le_bytes(b[0..4].try_into().unwrap()),
        _ => NRCELL_TYPE_NONE,
    };
    let pci = msg.tlv(0x11).and_then(|b| {
        if b.len() < 74 {
            return None;
        }
        let p = u16::from_le_bytes([b[0], b[1]]);
        let scs_e = u32::from_le_bytes(b[2..6].try_into().unwrap());
        let arfcn = u32::from_le_bytes(b[6..10].try_into().unwrap());
        let bands = decode_mask_le::<8>(&b[10..74])
            .map(|w| mask_words_to_bands(&w))
            .unwrap_or_default();
        Some(NrCellLockPci {
            pci: p,
            scs_khz: scs_khz_from_enum(scs_e),
            arfcn,
            bands,
        })
    });
    let mut arfcns = Vec::new();
    if let Some(arr) = msg.tlv(0x12) {
        if !arr.is_empty() {
            let count = arr[0] as usize;
            for i in 0..count {
                let off = 1 + i * 8;
                if off + 8 > arr.len() {
                    break;
                }
                let arfcn = u32::from_le_bytes(arr[off..off + 4].try_into().unwrap());
                let scs_e = u32::from_le_bytes(arr[off + 4..off + 8].try_into().unwrap());
                arfcns.push(NrCellLockArfcn {
                    arfcn,
                    scs_khz: scs_khz_from_enum(scs_e),
                });
            }
        }
    }
    NrCellLockState {
        lock_type,
        pci,
        arfcns,
    }
}

pub fn get_lte_cell_lock(nas: &Client) -> Result<LteCellLockState, Error> {
    let reply = nas.call(Message::request(GET_LTE_CELL_LOCK), TIMEOUT)?;
    Ok(parse_lte_cell_lock(&reply))
}

pub fn set_lte_cell_lock(nas: &Client, earfcn: u32, pci: u16) -> Result<(), Error> {
    let msg = lte_cell_lock_request(earfcn, pci);
    let summary = summarize_tlvs(&msg);
    nas.call(msg, TIMEOUT)
        .map(drop)
        .map_err(|e| e.with_context(format!("step=lte-cell-lock {summary}")))
}

pub fn clear_lte_cell_lock(nas: &Client) -> Result<(), Error> {
    let msg = lte_cell_lock_clear_request();
    let summary = summarize_tlvs(&msg);
    nas.call(msg, TIMEOUT)
        .map(drop)
        .map_err(|e| e.with_context(format!("step=lte-cell-unlock {summary}")))
}

pub fn get_nr_cell_lock(nas: &Client) -> Result<NrCellLockState, Error> {
    let reply = nas.call(Message::request(GET_NR_CELL_LOCK), TIMEOUT)?;
    Ok(parse_nr_cell_lock(&reply))
}

pub fn set_nr_cell_lock_pci(
    nas: &Client,
    arfcn: u32,
    pci: u16,
    scs_khz: u32,
    band: u16,
) -> Result<(), Error> {
    let msg = nr_cell_lock_pci_request(arfcn, pci, scs_khz, band)?;
    let summary = summarize_tlvs(&msg);
    nas.call(msg, TIMEOUT)
        .map(drop)
        .map_err(|e| e.with_context(format!("step=nr-cell-lock-pci {summary}")))
}

pub fn set_nr_cell_lock_arfcn(nas: &Client, arfcn: u32, scs_khz: u32) -> Result<(), Error> {
    let msg = nr_cell_lock_arfcn_request(arfcn, scs_khz)?;
    let summary = summarize_tlvs(&msg);
    nas.call(msg, TIMEOUT)
        .map(drop)
        .map_err(|e| e.with_context(format!("step=nr-cell-lock-arfcn {summary}")))
}

/// Clear NR5G cell lock idempotently: query GET 0x010F first and skip SET if
/// already unlocked, because Qualcomm firmware rejects type=2 when inactive.
/// Returns `Ok(true)` if a clear command was sent, `Ok(false)` if already clear.
pub fn clear_nr_cell_lock(nas: &Client) -> Result<bool, Error> {
    if let Ok(state) = get_nr_cell_lock(nas) {
        if state.lock_type == NRCELL_TYPE_NONE {
            return Ok(false);
        }
    }
    let msg = nr_cell_lock_clear_request();
    let summary = summarize_tlvs(&msg);
    nas.call(msg, TIMEOUT)
        .map(|_| true)
        .map_err(|e| e.with_context(format!("step=nr-cell-unlock {summary}")))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn network_scan_constants_and_masks_match_spec() {
        assert_eq!(NETWORK_SCAN, 0x0021);
        assert_eq!(TIMEOUT, Duration::from_secs(8));
        assert_eq!(NETWORK_SCAN_TIMEOUT, Duration::from_secs(60));
        assert_eq!(PlmnScanRat::parse("auto"), Some(PlmnScanRat::Auto));
        assert_eq!(PlmnScanRat::parse("nr"), Some(PlmnScanRat::Nr));
        assert_eq!(PlmnScanRat::parse("lte"), Some(PlmnScanRat::Lte));
        assert_eq!(PlmnScanRat::parse("gsm"), None);
        assert_eq!(PlmnScanRat::Auto.network_type(), 0x04);
        assert_eq!(PlmnScanRat::Auto.retry_network_type(), Some(0x44));
        assert_eq!(PlmnScanRat::Nr.network_type(), 0x40);
        assert_eq!(PlmnScanRat::Nr.retry_network_type(), None);
        assert_eq!(PlmnScanRat::Lte.network_type(), 0x04);
        assert_eq!(PlmnScanRat::Lte.retry_network_type(), None);
    }

    fn push_net_info(buf: &mut Vec<u8>, mcc: u16, mnc: u16, status: u8, desc: &[u8]) {
        buf.extend_from_slice(&mcc.to_le_bytes());
        buf.extend_from_slice(&mnc.to_le_bytes());
        buf.push(status);
        buf.push(desc.len() as u8);
        buf.extend_from_slice(desc);
    }

    #[test]
    fn parses_and_sorts_network_scan_tlvs() {
        let mut net = Vec::new();
        net.extend_from_slice(&6u16.to_le_bytes());
        push_net_info(&mut net, 310, 26, NETWORK_STATUS_AVAILABLE, b"T-Mobile");
        push_net_info(&mut net, 310, 410, NETWORK_STATUS_FORBIDDEN, b"AT&T Forbidden");
        push_net_info(&mut net, 310, 410, NETWORK_STATUS_FORBIDDEN | NETWORK_STATUS_HOME, b"");
        push_net_info(&mut net, 310, 120, NETWORK_STATUS_HOME | NETWORK_STATUS_PREFERRED, b"Preferred");
        push_net_info(&mut net, 310, 260, NETWORK_STATUS_CURRENT_SERVING | NETWORK_STATUS_ROAMING, b"Current\"Op");
        push_net_info(&mut net, 0, 1, NETWORK_STATUS_AVAILABLE, b"Invalid MCC zero");

        let mut rat = Vec::new();
        rat.extend_from_slice(&4u16.to_le_bytes());
        for (mcc, mnc, radio) in [
            (310u16, 26u16, RADIO_LTE),
            (310, 410, RADIO_5GNR),
            (310, 120, RADIO_LTE),
            (310, 120, RADIO_5GNR),
        ] {
            rat.extend_from_slice(&mcc.to_le_bytes());
            rat.extend_from_slice(&mnc.to_le_bytes());
            rat.push(radio);
        }

        let mut pcs = Vec::new();
        pcs.extend_from_slice(&2u16.to_le_bytes());
        for (mcc, mnc, flag) in [(310u16, 410u16, 0u8), (310, 26, 1u8)] {
            pcs.extend_from_slice(&mcc.to_le_bytes());
            pcs.extend_from_slice(&mnc.to_le_bytes());
            pcs.push(flag);
        }

        let msg = Message::response(1, NETWORK_SCAN)
            .with_ok_result()
            .with(0x10, net)
            .with(0x11, rat)
            .with(0x12, pcs);
        let items = parse_network_scan(&msg);
        assert_eq!(items.len(), 4, "MCC 0 skipped and duplicates merged");

        assert_eq!(items[0].plmn_str(), "310-260");
        assert!(items[0].current && items[0].roaming);
        assert_eq!(items[1].mnc, 120);
        assert!(items[1].preferred && items[1].home && items[1].has_5g && items[1].has_4g);
        assert_eq!(items[1].rat_label(), "5G/4G");
        assert_eq!(items[2].mnc, 26);
        assert!(items[2].pcs, "0x12 PCS flag sets 3-digit MNC format");
        assert_eq!(items[2].mnc_str(), "026");
        assert!(items[2].has_4g && !items[2].has_5g);
        assert_eq!(items[2].rat_label(), "4G");
        assert_eq!(items[3].mnc, 410);
        assert!(items[3].forbidden, "forbidden flag merged from duplicate entry");
        assert!(items[3].pcs, "mnc>=100 always uses 3-digit MNC format (matches C reference)");

        let json = format_network_scan_json(&items);
        assert!(json.starts_with("{\"ok\":true,\"count\":4,\"items\":[{\"mcc\":\"310\""));
        assert_eq!(json.lines().count(), 1);
        assert!(json.contains("Current\\\"Op"), "quotes escaped in JSON name");
        let ctrl = char::from(1u8);
        assert_eq!(escape_json_string(&format!("a\\b\n\t{ctrl}")), "a\\\\b\\n\\t\\u0001");

        let text = format_network_scan_text(&items);
        assert!(text.contains("PLMN Scan    : 4 network(s)"));

        let bad = Message::response(1, NETWORK_SCAN).with(0x10, [0x04, 0x00, 0x34, 0x01]);
        assert!(parse_network_scan(&bad).is_empty());
        let bad2 = Message::response(1, NETWORK_SCAN).with(0x10, [0x01, 0x00, 0x34, 0x01, 0x02, 0x01]);
        assert!(parse_network_scan(&bad2).is_empty());
    }

    #[test]
    fn encodes_network_selection_0033_requests() {
        let auto = NetworkSelection::parse("auto", None, None).unwrap();
        let m = auto.to_message(false);
        assert_eq!(m.id, SET_SYSTEM_SELECTION_PREFERENCE);
        assert_eq!(m.id, 0x0033);
        assert_eq!(m.tlv(0x17), Some(&[0x00][..]));
        assert_eq!(m.tlv(0x16), Some(&[0, 0, 0, 0, 0][..]));
        assert_eq!(m.tlv(0x1a), None);

        let mp = auto.to_message(true);
        assert_eq!(mp.tlv(0x17), Some(&[0x01][..]));

        let man2 = NetworkSelection::parse("manual", Some("460"), Some("00")).unwrap();
        let m2 = man2.to_message(false);
        assert_eq!(m2.tlv(0x17), Some(&[0x00][..]));
        assert_eq!(m2.tlv(0x16), Some(&[0x01, 0xcc, 0x01, 0x00, 0x00][..]));
        assert_eq!(m2.tlv(0x1a), Some(&[0][..]));

        let man3 = NetworkSelection::parse("manual", Some("310"), Some("410")).unwrap();
        let m3 = man3.to_message(true);
        assert_eq!(m3.tlv(0x17), Some(&[0x01][..]));
        assert_eq!(m3.tlv(0x16), Some(&[0x01, 0x36, 0x01, 0x9a, 0x01][..]));
        assert_eq!(m3.tlv(0x1a), Some(&[1][..]));

        assert!(NetworkSelection::parse("auto", Some("460"), Some("00")).is_err());
        assert!(NetworkSelection::parse("manual", Some("46"), Some("00")).is_err());
        assert!(NetworkSelection::parse("manual", Some("460"), None).is_err());
        assert!(NetworkSelection::parse("manual", Some("460"), Some("1234")).is_err());
        assert!(NetworkSelection::parse("manual", Some("abc"), Some("00")).is_err());
        assert!(NetworkSelection::parse("bogus", None, None).is_err());
    }

    #[test]
    fn checks_selection_update_readback_mismatches() {
        let lte = bands_to_mask_words::<4>(&[1, 3, 66]);
        let sa = bands_to_mask_words::<8>(&[1, 78]);
        let nsa = bands_to_mask_words::<8>(&[41, 78]);
        let update = SelectionUpdate {
            ext_lte_band_pref: Some(lte),
            nr5g_sa_band_pref: Some(sa),
            nr5g_nsa_band_pref: Some(nsa),
            ..SelectionUpdate::default()
        };
        let ok_prefs = SelectionPreferences {
            ext_lte_band_pref: Some(lte),
            nr5g_sa_band_pref: Some(sa),
            nr5g_nsa_band_pref: Some(nsa),
            ..SelectionPreferences::default()
        };
        assert!(selection_update_mismatches(&update, &ok_prefs).is_empty());
        let mut bad_prefs = ok_prefs;
        bad_prefs.nr5g_sa_band_pref = Some([0; 8]);
        assert_eq!(selection_update_mismatches(&update, &bad_prefs).len(), 1);
        bad_prefs.ext_lte_band_pref = Some([1, 0, 0, 0]);
        assert_eq!(selection_update_mismatches(&update, &bad_prefs).len(), 2);
    }


    #[test]
    fn parses_serving_system_and_plmn_names() {
        let mut plmn = vec![460u16.to_le_bytes()[0], 460u16.to_le_bytes()[1], 11, 0, 2, b'C', b'T'];
        let msg = Message::response(1, GET_SERVING_SYSTEM)
            .with_ok_result()
            .with(0x01, [1, 1, 1, 2, 2, RADIO_LTE, RADIO_5GNR])
            .with(0x10, [1])
            .with(0x12, plmn.split_off(0))
            .with(0x1c, 0x1234u16.to_le_bytes())
            .with(0x1d, 0x00ab_cdefu32.to_le_bytes())
            .with(0x21, [2u8, 3, 0, 0, 0])
            .with(0x24, 5432u16.to_le_bytes());
        let s = parse_serving_system(&msg).unwrap();
        assert!(s.registered());
        assert_eq!(s.technology(), Technology::G5);
        assert_eq!(s.roaming, Some(false));
        assert_eq!(s.mcc, Some(460));
        assert_eq!(s.mnc, Some(11));
        assert_eq!(s.operator_name.as_deref(), Some("China Telecom"));
        assert_eq!(s.lac, Some(0x1234));
        assert_eq!(s.cell_id, Some(0x00ab_cdef));
        assert_eq!(s.lte_tac, Some(5432));
        assert_eq!(s.service_status, Some(2));
        assert_eq!(s.service_capability, Some(3));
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
            lac: None,
            cell_id: None,
            lte_tac: None,
            service_status: None,
            service_capability: None,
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

        // LTE System Info v2 (0x14/0x19) and NR5G System Info (0x4A/0x4B/0x50).
        let mut sys_v2 = vec![0u8; 29];
        sys_v2[0] = 1; sys_v2[1] = 3; // domain valid: CS+PS
        sys_v2[2] = 1; sys_v2[3] = 2; // svc cap valid: PS
        sys_v2[11] = 1; sys_v2[12..16].copy_from_slice(&0x0011_2233u32.to_le_bytes());
        sys_v2[19] = 1; sys_v2[20..23].copy_from_slice(b"460"); sys_v2[23..26].copy_from_slice(b"11\0");
        sys_v2[26] = 1; sys_v2[27..29].copy_from_slice(&12345u16.to_le_bytes());
        let si_full = parse_system_info(
            &Message::response(2, GET_SYSTEM_INFO)
                .with(0x14, [2u8, 2, 1])
                .with(0x19, sys_v2.clone())
                .with(0x4a, [2u8, 2, 1])
                .with(0x4b, sys_v2)
                .with(0x50, [0x01u8, 0x02, 0x03]),
        );
        let lte_s = si_full.lte_sys.unwrap();
        assert_eq!(lte_s.service_status, Some(2));
        assert_eq!(lte_s.domain, Some(3));
        assert_eq!(lte_s.cell_id, Some(0x0011_2233));
        assert_eq!(lte_s.tac, Some(12345));
        assert_eq!(lte_s.mcc.as_deref(), Some("460"));
        assert_eq!(lte_s.mnc.as_deref(), Some("11"));
        let nr_s = si_full.nr5g_sys.unwrap();
        assert_eq!(nr_s.tac, Some(0x010203));
        assert_eq!(nas_service_status_name(2), "Available");
        assert_eq!(nas_service_domain_name(3), "CS+PS");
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

        let mut inter = vec![0u8, 1u8]; // connected, 1 frequency group
        inter.extend_from_slice(&0u16.to_le_bytes()); // overridden by TLV 0x28
        inter.extend_from_slice(&[5, 2, 1]); // thresholds
        inter.push(1); // 1 cell
        inter.extend_from_slice(&501u16.to_le_bytes()); // PCI
        inter.extend_from_slice(&(-125i16).to_le_bytes()); // -12.5 dB
        inter.extend_from_slice(&(-1045i16).to_le_bytes()); // -104.5 dBm
        inter.extend_from_slice(&(-780i16).to_le_bytes()); // -78.0 dBm
        inter.extend_from_slice(&(8i16).to_le_bytes());
        let mut ext_inter = vec![1u8];
        ext_inter.extend_from_slice(&68586u32.to_le_bytes()); // B71 > 65535

        // TLV 0x15: LTE Info Neighboring GSM (1 freq, 1 cell).
        let mut nb_gsm = vec![0u8, 1u8, 4, 2, 1, 0xff, 1];
        nb_gsm.extend_from_slice(&100u16.to_le_bytes()); // ARFCN
        nb_gsm.extend_from_slice(&[0u8, 1u8, 0x2a]); // band1900, valid, BSIC
        nb_gsm.extend_from_slice(&(-850i16).to_le_bytes()); // -85.0 dBm
        nb_gsm.extend_from_slice(&5i16.to_le_bytes());

        // TLV 0x16: LTE Info Neighboring WCDMA (1 freq, 1 cell).
        let mut nb_wcdma = vec![0u8, 1u8];
        nb_wcdma.extend_from_slice(&10713u16.to_le_bytes()); // UARFCN
        nb_wcdma.push(3u8); // prio
        nb_wcdma.extend_from_slice(&10u16.to_le_bytes()); // high
        nb_wcdma.extend_from_slice(&5u16.to_le_bytes()); // low
        nb_wcdma.push(1u8); // 1 cell
        nb_wcdma.extend_from_slice(&222u16.to_le_bytes()); // PSC
        nb_wcdma.extend_from_slice(&(-920i16).to_le_bytes()); // RSCP -92.0 dBm
        nb_wcdma.extend_from_slice(&(-85i16).to_le_bytes()); // Ec/No -8.5 dB
        nb_wcdma.extend_from_slice(&6i16.to_le_bytes()); // srxlev

        let msg = Message::response(1, GET_CELL_LOCATION_INFO)
            .with_ok_result()
            .with(0x13, lte)
            .with(0x14, inter)
            .with(0x15, nb_gsm)
            .with(0x16, nb_wcdma)
            .with(0x1e, 42u32.to_le_bytes())
            .with(0x27, 66536u32.to_le_bytes())
            .with(0x28, ext_inter)
            .with(0x2e, 633984u32.to_le_bytes())
            .with(0x2f, nr);
        let cli = parse_cell_location_info(&msg);
        let l = cli.lte.unwrap();
        assert_eq!(l.mcc, "460");
        assert_eq!(l.mnc, "01");
        assert_eq!(l.tac, 12345);
        assert_eq!(l.global_cell_id, 0x0012_3456);
        assert_eq!(l.earfcn, 66536);
        assert_eq!(l.pci, 321);
        assert_eq!(l.neighbors.len(), 1);
        assert_eq!(l.neighbors[0].pci, 322);
        assert!((l.neighbors[0].rsrp_dbm() - (-98.0)).abs() < 0.01);
        assert!((l.neighbors[0].rsrq_db() - (-11.5)).abs() < 0.01);
        assert!((l.neighbors[0].rssi_dbm() - (-70.0)).abs() < 0.01);
        assert_eq!(cli.lte_inter_freq.len(), 1);
        assert_eq!(cli.lte_inter_freq[0].earfcn, 68586);
        assert_eq!(cli.lte_inter_freq[0].cells[0].pci, 501);
        assert!((cli.lte_inter_freq[0].cells[0].rsrp_dbm() - (-104.5)).abs() < 0.01);
        assert_eq!(cli.lte_neighbor_gsm.len(), 1);
        assert_eq!(cli.lte_neighbor_gsm[0].arfcn, 100);
        assert_eq!(cli.lte_neighbor_gsm[0].bsic, 0x2a);
        assert!((cli.lte_neighbor_gsm[0].rssi_dbm() - (-85.0)).abs() < 0.01);
        assert_eq!(cli.lte_neighbor_wcdma.len(), 1);
        assert_eq!(cli.lte_neighbor_wcdma[0].uarfcn, 10713);
        assert_eq!(cli.lte_neighbor_wcdma[0].psc, 222);
        assert!((cli.lte_neighbor_wcdma[0].rscp_dbm() - (-92.0)).abs() < 0.01);
        assert!((cli.lte_neighbor_wcdma[0].ecio_db() - (-8.5)).abs() < 0.01);
        assert!(cli.raw_tlvs.contains("0x2f:22"));
        assert!(cli.raw_tlvs.contains("0x15:"));
        assert!(cli.raw_tlvs.contains("0x16:"));
        assert_eq!(cli.lte_timing_advance, Some(42));

        let n = cli.nr5g.unwrap();
        assert_eq!(n.mcc, "460");
        assert_eq!(n.mnc, "00");
        assert_eq!(n.tac, 0x010203);
        assert_eq!(n.global_cell_id, 0x1122_3344_55);
        assert_eq!(n.pci, 444);
        assert_eq!(n.arfcn, Some(633984));
        assert!((n.rsrp_dbm() - (-89.0)).abs() < 0.01);
        assert!((n.rsrq_db() - (-11.0)).abs() < 0.01);
        assert!((n.snr_db() - 16.0).abs() < 0.01);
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
        // Must NEVER emit both 0x15 and 0x24 in the same 0x0033 message.
        // B66 > 64 -> extended 0x24 ONLY.
        assert_eq!(set_msg.tlv(0x15), None);
        assert_eq!(set_msg.tlv(0x24), Some(encode_mask_le(&lte_mask).as_slice()));
        assert_eq!(set_msg.tlv(0x2f), Some(encode_mask_le(&sa_mask).as_slice()));
        assert_eq!(set_msg.tlv(0x30), Some(encode_mask_le(&nsa_mask).as_slice()));
        assert_eq!(set_msg.tlv(0x18), Some(&SERVICE_DOMAIN_CS_PS.to_le_bytes()[..]));
        assert_eq!(set_msg.tlv(0x21), Some(&USAGE_DATA_CENTRIC.to_le_bytes()[..]));
        assert_eq!(set_msg.tlv(0x23), Some(&VOICE_PS_PREFERRED.to_le_bytes()[..]));

        // B1..B64 only -> legacy 0x15 ONLY (no 0x24) when force_ext is false.
        let low_lte = SelectionUpdate::default().with_lte_bands(&[1, 3, 41]);
        let low_msg = low_lte.to_message();
        assert!(low_msg.tlv(0x15).is_some());
        assert_eq!(low_msg.tlv(0x24), None);

        // When modem supports extended LTE masks (prefer_ext_lte=true), low bands
        // MUST be sent via 0x24 alone so previously enabled bands > 64 get cleared.
        let ext_steps = low_lte.to_incremental_messages_mode(true);
        assert_eq!(ext_steps.len(), 1);
        assert_eq!(ext_steps[0].1.tlv(0x15), None);
        let ext_val = ext_steps[0].1.tlv(0x24).unwrap();
        assert_eq!(ext_val.len(), 32);
        assert_eq!(decode_mask_le::<4>(ext_val).unwrap()[1..], [0, 0, 0]);

        // Incremental steps isolate each band family like qcom-band-menu.c.
        let steps = upd.to_incremental_messages();
        let names: Vec<&str> = steps.iter().map(|(n, _)| *n).collect();
        assert_eq!(names, vec!["mode", "domain/voice", "legacy-bands", "lte-bands", "nr-sa-bands", "nr-nsa-bands"]);
        assert!(steps.iter().all(|(_, m)| m.tlv(0x17) == Some(&[CHANGE_POWER_CYCLE][..])));
        let lte_step = &steps[3].1;
        assert_eq!(lte_step.tlv(0x15), None);
        assert!(lte_step.tlv(0x24).is_some());
        assert_eq!(lte_step.tlv(0x2f), None);

        let perm = SelectionUpdate { permanent: true, ..upd };
        assert_eq!(perm.to_message().tlv(0x17), Some(&[CHANGE_PERMANENT][..]));
    }

    #[test]
    fn encodes_and_decodes_lte_and_nr_cell_locks() {
        // LTE lock: 0x00D8 with count=1, pci LE u16, earfcn LE u32, apply=1.
        let lte_lock = lte_cell_lock_request(68586, 321);
        assert_eq!(lte_lock.id, SET_LTE_CELL_LOCK);
        let mut expected = vec![1u8];
        expected.extend_from_slice(&321u16.to_le_bytes());
        expected.extend_from_slice(&68586u32.to_le_bytes());
        assert_eq!(lte_lock.tlv(0x01), Some(expected.as_slice()));
        assert_eq!(lte_lock.tlv(0x10), Some(&[1u8][..]));

        // LTE clear: count=0, apply=1.
        let lte_clr = lte_cell_lock_clear_request();
        assert_eq!(lte_clr.tlv(0x01), Some(&[0u8][..]));
        assert_eq!(lte_clr.tlv(0x10), Some(&[1u8][..]));

        // LTE GET: 0x00D7 TLV 0x10 has u16 PCI + u16 EARFCN.
        let mut get_lte = vec![1u8];
        get_lte.extend_from_slice(&321u16.to_le_bytes());
        get_lte.extend_from_slice(&1650u16.to_le_bytes());
        let parsed_lte = parse_lte_cell_lock(&Message::response(1, GET_LTE_CELL_LOCK).with(0x10, get_lte));
        assert_eq!(parsed_lte.entries, vec![LteCellLockEntry { pci: 321, earfcn: 1650 }]);

        // NR PCI lock: 0x010E type=0 + 74-byte TLV 0x10.
        let nr_pci = nr_cell_lock_pci_request(633984, 444, 30, 78).unwrap();
        assert_eq!(nr_pci.id, SET_NR_CELL_LOCK);
        assert_eq!(nr_pci.tlv(0x01), Some(&NRCELL_TYPE_PCI.to_le_bytes()[..]));
        let pval = nr_pci.tlv(0x10).unwrap();
        assert_eq!(pval.len(), 74);
        assert_eq!(u16::from_le_bytes([pval[0], pval[1]]), 444);
        assert_eq!(u32::from_le_bytes(pval[2..6].try_into().unwrap()), 1); // 30 kHz
        assert_eq!(u32::from_le_bytes(pval[6..10].try_into().unwrap()), 633984);
        let band_mask = decode_mask_le::<8>(&pval[10..74]).unwrap();
        assert_eq!(mask_words_to_bands(&band_mask), vec![78]);

        // NR GET round-trip.
        let nr_get = Message::response(2, GET_NR_CELL_LOCK)
            .with(0x10, NRCELL_TYPE_PCI.to_le_bytes())
            .with(0x11, pval.to_vec());
        let parsed_nr = parse_nr_cell_lock(&nr_get);
        assert_eq!(parsed_nr.lock_type, NRCELL_TYPE_PCI);
        let np = parsed_nr.pci.unwrap();
        assert_eq!((np.pci, np.scs_khz, np.arfcn, np.bands), (444, Some(30), 633984, vec![78]));

        // NR ARFCN lock: type=1 + 9-byte TLV 0x11.
        let nr_arfcn = nr_cell_lock_arfcn_request(633984, 30).unwrap();
        assert_eq!(nr_arfcn.tlv(0x01), Some(&NRCELL_TYPE_ARFCN.to_le_bytes()[..]));
        let aval = nr_arfcn.tlv(0x11).unwrap();
        assert_eq!(aval.len(), 9);
        assert_eq!(aval[0], 1);
        assert_eq!(u32::from_le_bytes(aval[1..5].try_into().unwrap()), 633984);
        assert_eq!(u32::from_le_bytes(aval[5..9].try_into().unwrap()), 1);

        // NR clear: type=2.
        assert_eq!(nr_cell_lock_clear_request().tlv(0x01), Some(&NRCELL_TYPE_NONE.to_le_bytes()[..]));

        // Invalid SCS / band rejected.
        assert!(nr_cell_lock_pci_request(633984, 100, 25, 78).is_err());
        assert!(nr_cell_lock_pci_request(633984, 100, 30, 0).is_err());
        assert!(nr_cell_lock_arfcn_request(633984, 99).is_err());
    }

    #[test]
    fn encodes_nas_bind_subscription_0x0045() {
        let p = bind_subscription_request(SUBSCRIPTION_PRIMARY);
        assert_eq!(p.id, 0x0045);
        assert_eq!(p.tlv(0x01), Some(&[0u8][..]));

        let s = bind_subscription_request(SUBSCRIPTION_SECONDARY);
        assert_eq!(s.id, 0x0045);
        assert_eq!(s.tlv(0x01), Some(&[1u8][..]));
    }

    #[test]
    fn converts_nr_arfcn_to_mhz_and_infers_band() {
        let f627 = nr_arfcn_to_mhz(627264).unwrap();
        assert!((f627 - 3408.96).abs() < 0.001, "got {f627}");
        assert_eq!(infer_nr_band(f627), "n78");

        let f633 = nr_arfcn_to_mhz(633984).unwrap();
        assert!((f633 - 3509.76).abs() < 0.001, "got {f633}");
        assert_eq!(infer_nr_band(f633), "n78");

        let f504 = nr_arfcn_to_mhz(504990).unwrap();
        assert!((f504 - 2524.95).abs() < 0.001, "got {f504}");
        assert_eq!(infer_nr_band(f504), "n41");

        let f155 = nr_arfcn_to_mhz(155570).unwrap();
        assert!((f155 - 777.85).abs() < 0.001, "got {f155}");
        assert_eq!(infer_nr_band(f155), "n28");

        assert_eq!(nr_arfcn_to_mhz(9_999_999), None);
    }

    #[test]
    fn parses_arfcn_list_nr_ca_rrc_and_neighbors() {
        let mut serving = vec![2u8];
        serving.extend_from_slice(&633984u32.to_le_bytes()); // n78 CC0
        serving.extend_from_slice(&627264u32.to_le_bytes()); // n78 CC1 (NR-CA)
        let mut neighbor = vec![2u8];
        neighbor.extend_from_slice(&155570u32.to_le_bytes()); // n28
        neighbor.extend_from_slice(&504990u32.to_le_bytes()); // n41

        let msg = Message::response(1, GET_ARFCN_LIST)
            .with_ok_result()
            .with(0x19, 4i32.to_le_bytes()) // LTE Connected
            .with(0x1b, 1i32.to_le_bytes()) // NR Connected
            .with(0x1c, serving)
            .with(0x1d, neighbor);
        let list = parse_arfcn_list(&msg).unwrap();
        assert_eq!(list.lte_rrc, Some(4));
        assert_eq!(lte_rrc_state_name(4), "Connected");
        assert_eq!(list.nr_rrc, Some(1));
        assert_eq!(nr_rrc_state_name(1), "Connected");
        assert_eq!(list.nr_ca_count(), 2);
        assert_eq!(list.nr_serving.as_deref(), Some(&[633984u32, 627264u32][..]));
        assert_eq!(list.nr_neighbor.as_deref(), Some(&[155570u32, 504990u32][..]));

        // Truncated 0x1c must fail cleanly.
        let bad = Message::response(2, GET_ARFCN_LIST)
            .with_ok_result()
            .with(0x1c, [2u8, 1, 2, 3]);
        assert!(matches!(parse_arfcn_list(&bad), Err(Error::Malformed(_))));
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

    #[test]
    fn parses_phy_channel_info_0x0148_real_device_bytes() {
        // Real bixi capture (`raw 0x03 0x0148`):
        // TLV 0x10=[0x0c] (RADIO_NR5G), TLV 0x11=[4b,01,00,00,11,00,00,00]
        // (PCI=0x014b=331, BW enum 17 = NR 100 MHz), TLV 0x13=[0x0d,0x01] (269).
        let msg = Message::response(1, GET_PHY_CHANNEL_INFO)
            .with_ok_result()
            .with(0x10, [0x0c])
            .with(0x11, [0x4b, 0x01, 0x00, 0x00, 0x11, 0x00, 0x00, 0x00])
            .with(0x13, [0x0d, 0x01]);
        let phy = parse_phy_channel_info(&msg);
        assert_eq!(phy.radio, Some(RADIO_5GNR));
        assert_eq!(phy.pci, Some(331));
        assert_eq!(phy.bw_code, Some(17));
        assert_eq!(phy.bandwidth_name(), Some("NR 100 MHz"));
        assert_eq!(phy.extra_u16, Some(269));

        // Boundary: 1007 is the highest valid NR PCI.
        let mut max_ch = 1007u32.to_le_bytes().to_vec();
        max_ch.extend_from_slice(&17u32.to_le_bytes());
        let max = Message::response(2, GET_PHY_CHANNEL_INFO)
            .with_ok_result()
            .with(0x11, max_ch);
        let parsed_max = parse_phy_channel_info(&max);
        assert_eq!(parsed_max.pci, Some(1007));
        assert_eq!(parsed_max.bw_code, Some(17));
        assert_eq!(parsed_max.radio, None);
        assert_eq!(parsed_max.extra_u16, None);

        // Out-of-range PCI (1008) must be dropped while the bandwidth still parses.
        let mut bad_ch = 1008u32.to_le_bytes().to_vec();
        bad_ch.extend_from_slice(&17u32.to_le_bytes());
        let bad = Message::response(3, GET_PHY_CHANNEL_INFO)
            .with_ok_result()
            .with(0x10, [RADIO_5GNR])
            .with(0x11, bad_ch);
        let parsed_bad = parse_phy_channel_info(&bad);
        assert_eq!(parsed_bad.pci, None);
        assert_eq!(parsed_bad.bw_code, Some(17));

        // Truncated TLVs must not panic and must leave fields unset.
        let short = Message::response(4, GET_PHY_CHANNEL_INFO)
            .with_ok_result()
            .with(0x10, Vec::<u8>::new())
            .with(0x11, [0x4b, 0x01, 0x00])
            .with(0x13, [0x0d]);
        let parsed_short = parse_phy_channel_info(&short);
        assert_eq!(parsed_short, PhyChannelInfo::default());
    }
}
