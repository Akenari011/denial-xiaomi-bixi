//! Read-only QMI WDS (0x01) runtime settings (0x002D), channel rates (0x0023),
//! data bearer technology (0x0044), default/active profile settings (0x0049 / 0x002B),
//! and QMI QoS (0x04) network status (0x0027).
//!
//! Strictly read-only: never modifies, starts, or stops any active data call or profile.
//! Note: Upstream libqmi exposes configured LTE QCI + GBR/MBR via WDS 0x002B TLV 0x2E,
//! UMTS granted QoS bitrates via WDS 0x002D TLV 0x17, and current/max channel rates via
//! WDS 0x0023. Dynamic NR 5QI and 5GSM Session-AMBR are not exposed by standard libqmi
//! WDS/QoS messages (those require baseband DIAG OTA logs) and display as `N/A` when absent.

use std::net::{Ipv4Addr, Ipv6Addr};
use std::time::Duration;

use crate::qmi::{
    service, Client, Error, Message, ERR_INFO_UNAVAILABLE, ERR_INVALID_ARG, ERR_NOT_SUPPORTED,
    ERR_NO_ENTRY, ERR_OUT_OF_CALL,
};

pub const GET_CHANNEL_RATES: u16 = 0x0023;
pub const GET_PROFILE_SETTINGS: u16 = 0x002b;
pub const GET_CURRENT_SETTINGS: u16 = 0x002d;
pub const GET_CURRENT_DATA_BEARER_TECH: u16 = 0x0044;
pub const GET_DEFAULT_PROFILE_NUMBER: u16 = 0x0049;
pub const BIND_MUX_DATA_PORT: u16 = 0x00a2;
pub const BIND_SUBSCRIPTION: u16 = 0x00af;

// QMI QoS (0x04) read-only message.
pub const QOS_GET_NETWORK_STATUS: u16 = 0x0027;

// QmiWdsRequestedSettings bits (verified from upstream libqmi qmi-enums-wds.h).
pub const REQ_PROFILE_ID: u32 = 1 << 0;
pub const REQ_PROFILE_NAME: u32 = 1 << 1;
pub const REQ_PDP_TYPE: u32 = 1 << 2;
pub const REQ_APN_NAME: u32 = 1 << 3;
pub const REQ_DNS_ADDRESS: u32 = 1 << 4;
pub const REQ_GRANTED_QOS: u32 = 1 << 5;
pub const REQ_IP_ADDRESS: u32 = 1 << 8;
pub const REQ_GATEWAY_INFO: u32 = 1 << 9;
pub const REQ_MTU: u32 = 1 << 13;
pub const REQ_IP_FAMILY: u32 = 1 << 15;
pub const REQ_EXTENDED_TECH: u32 = 1 << 17;
pub const REQ_DEFAULT_MASK: u32 = REQ_PROFILE_ID
    | REQ_PROFILE_NAME
    | REQ_PDP_TYPE
    | REQ_APN_NAME
    | REQ_DNS_ADDRESS
    | REQ_GRANTED_QOS
    | REQ_IP_ADDRESS
    | REQ_GATEWAY_INFO
    | REQ_MTU
    | REQ_IP_FAMILY
    | REQ_EXTENDED_TECH;

pub const PROFILE_TYPE_3GPP: u8 = 0;
pub const PROFILE_FAMILY_EMBEDDED: u8 = 0;

// Embedded IPA endpoint 1 (matches bixi/SM8750 dmail device.toml).
const ENDPOINT_EMBEDDED: u32 = 4;
const DEFAULT_IFACE: u32 = 1;
const DEFAULT_MUX_ID: u8 = 1;
const SUBSCRIPTION_PRIMARY: u32 = 1;

const LOOKUP_TIMEOUT: Duration = Duration::from_secs(2);
const TIMEOUT: Duration = Duration::from_secs(4);

/// WDS 0x0023 Channel Rates (bits per second).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChannelRates {
    pub tx_bps: u32,
    pub rx_bps: u32,
    pub max_tx_bps: u32,
    pub max_rx_bps: u32,
}

/// WDS 0x002D TLV 0x17 UMTS Granted QoS (bitrate subset, 33-byte struct per libqmi).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GrantedQos {
    pub traffic_class: u8,
    pub max_ul_bps: u32,
    pub max_dl_bps: u32,
    pub guaranteed_ul_bps: u32,
    pub guaranteed_dl_bps: u32,
}

/// WDS 0x002B TLV 0x2E LTE QoS Parameters (QCI + GBR/MBR in bps per libqmi).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct LteQosParameters {
    pub qci: u8,
    pub guaranteed_dl_bps: u32,
    pub max_dl_bps: u32,
    pub guaranteed_ul_bps: u32,
    pub max_ul_bps: u32,
}

/// WDS 0x0044 Current Data Bearer Technology.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DataBearerTech {
    pub network_type: u8,
    pub rat_mask: u32,
    pub so_mask: u32,
}

impl DataBearerTech {
    pub fn describe(&self) -> String {
        match self.network_type {
            2 => {
                // 3GPP
                let mut rats = Vec::new();
                if self.rat_mask & (1 << 10) != 0 { rats.push("5GNR"); }
                if self.rat_mask & (1 << 5) != 0 { rats.push("LTE"); }
                if self.rat_mask & (1 << 9) != 0 { rats.push("TD-SCDMA"); }
                if self.rat_mask & (1 << 7) != 0 { rats.push("DC-HSPA+"); }
                if self.rat_mask & (1 << 6) != 0 { rats.push("HSPA+"); }
                if self.rat_mask & (1 << 2) != 0 { rats.push("HSDPA"); }
                if self.rat_mask & (1 << 3) != 0 { rats.push("HSUPA"); }
                if self.rat_mask & (1 << 0) != 0 { rats.push("WCDMA"); }
                if self.rat_mask & (1 << 4) != 0 { rats.push("EDGE"); }
                if self.rat_mask & (1 << 1) != 0 { rats.push("GPRS"); }
                if self.rat_mask & (1 << 15) != 0 { rats.push("Null"); }
                if rats.is_empty() {
                    format!("3GPP (rat={:#x})", self.rat_mask)
                } else {
                    format!("3GPP / {}", rats.join("+"))
                }
            }
            1 => format!("3GPP2 (rat={:#x})", self.rat_mask),
            _ => "Unknown".to_owned(),
        }
    }
}

/// Read-only WDS 0x002B profile snapshot (including LTE QoS QCI TLV 0x2E when reported).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WdsProfileInfo {
    pub profile_type: u8,
    pub profile_index: u8,
    pub name: Option<String>,
    pub apn: Option<String>,
    pub pdp_type: Option<u8>,
    pub lte_qos: Option<LteQosParameters>,
}

/// Combined read-only WDS + QoS session snapshot.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WdsSessionInfo {
    pub profile_id: Option<(u8, u8)>,
    pub profile_name: Option<String>,
    pub pdp_type: Option<u8>,
    pub ip_family: Option<u8>,
    pub ext_tech: Option<u16>,
    pub apn: Option<String>,
    pub ipv4_addr: Option<Ipv4Addr>,
    pub ipv4_prefix: Option<u8>,
    pub ipv4_gateway: Option<Ipv4Addr>,
    pub ipv4_dns: Vec<Ipv4Addr>,
    pub ipv6_addr: Option<(Ipv6Addr, u8)>,
    pub ipv6_gateway: Option<(Ipv6Addr, u8)>,
    pub ipv6_dns: Vec<Ipv6Addr>,
    pub mtu: Option<u32>,
    pub data_bearer: Option<DataBearerTech>,
    pub channel_rates: Option<ChannelRates>,
    pub granted_qos: Option<GrantedQos>,
    pub active_profile: Option<WdsProfileInfo>,
    pub qos_supported: Option<bool>,
    /// Whether the temporary client successfully bound mux/subscription.
    pub bound: bool,
    /// Optional human-readable ASCII note when data is unavailable or errors occurred (never fatal).
    pub note: Option<String>,
}

impl WdsSessionInfo {
    pub fn has_data(&self) -> bool {
        self.apn.is_some()
            || self.mtu.is_some()
            || self.ipv4_addr.is_some()
            || self.ipv6_addr.is_some()
            || self.data_bearer.is_some()
            || self.channel_rates.is_some()
            || self.granted_qos.is_some()
            || self.active_profile.is_some()
    }

    pub fn qci_value(&self) -> Option<u8> {
        self.active_profile
            .as_ref()
            .and_then(|p| p.lte_qos.as_ref())
            .map(|q| q.qci)
    }
}

pub fn pdp_type_name(v: u8) -> &'static str {
    match v {
        0 => "IPv4",
        1 => "PPP",
        2 => "IPv6",
        3 => "IPv4v6",
        4 => "Non-IP",
        _ => "Unknown",
    }
}

pub fn ip_family_name(v: u8) -> &'static str {
    match v {
        4 => "IPv4",
        6 => "IPv6",
        8 => "Unspecified",
        12 => "Ethernet",
        _ => "Unknown",
    }
}

pub fn profile_type_name(v: u8) -> &'static str {
    match v {
        0 => "3GPP",
        1 => "3GPP2",
        2 => "EPC",
        _ => "Other",
    }
}

pub fn traffic_class_name(v: u8) -> &'static str {
    match v {
        0 => "Subscribed",
        1 => "Conversational",
        2 => "Streaming",
        3 => "Interactive",
        4 => "Background",
        _ => "Unknown",
    }
}

pub fn ext_tech_name(v: u16) -> &'static str {
    match v {
        32769 => "CDMA",
        32772 => "UMTS",
        34944 => "EPC (LTE/NR)",
        34946 => "eMBMS",
        34952 => "Link-Local",
        _ => "Unknown",
    }
}

/// Format bits-per-second into human-readable Gbps / Mbps / kbps / bps.
pub fn format_bps(bps: u32) -> String {
    if bps >= 1_000_000_000 {
        format!("{:.2} Gbps", bps as f64 / 1_000_000_000.0)
    } else if bps >= 1_000_000 {
        format!("{:.1} Mbps", bps as f64 / 1_000_000.0)
    } else if bps >= 1_000 {
        format!("{:.1} kbps", bps as f64 / 1_000.0)
    } else {
        format!("{bps} bps")
    }
}

fn clean_ascii_tlv(msg: &Message, tag: u8) -> Option<String> {
    let v = msg.tlv(tag)?;
    let s = std::str::from_utf8(v).ok()?.trim_end_matches('\0').trim();
    (!s.is_empty() && s.is_ascii()).then(|| s.to_owned())
}

fn ipv4_tlv(msg: &Message, tag: u8) -> Option<Ipv4Addr> {
    match msg.tlv(tag) {
        Some(&[a, b, c, d]) => Some(Ipv4Addr::from(u32::from_le_bytes([a, b, c, d]))),
        _ => None,
    }
}

fn ipv6_with_prefix_tlv(msg: &Message, tag: u8) -> Option<(Ipv6Addr, u8)> {
    let v = msg.tlv(tag)?;
    if v.len() < 17 {
        return None;
    }
    let octets: [u8; 16] = v[0..16].try_into().ok()?;
    Some((Ipv6Addr::from(octets), v[16]))
}

fn ipv6_tlv(msg: &Message, tag: u8) -> Option<Ipv6Addr> {
    let v = msg.tlv(tag)?;
    let octets: [u8; 16] = v.get(0..16)?.try_into().ok()?;
    Some(Ipv6Addr::from(octets))
}

pub fn parse_channel_rates(msg: &Message) -> Result<ChannelRates, Error> {
    let v = msg
        .tlv(0x01)
        .ok_or(Error::Malformed("missing WDS channel rates TLV 0x01"))?;
    if v.len() < 16 {
        return Err(Error::Malformed("truncated WDS channel rates TLV 0x01"));
    }
    let u32_at = |o: usize| u32::from_le_bytes(v[o..o + 4].try_into().unwrap());
    Ok(ChannelRates {
        tx_bps: u32_at(0),
        rx_bps: u32_at(4),
        max_tx_bps: u32_at(8),
        max_rx_bps: u32_at(12),
    })
}

pub fn parse_data_bearer_tech(msg: &Message) -> Option<DataBearerTech> {
    let v = msg.tlv(0x01)?;
    if v.len() < 9 {
        return None;
    }
    Some(DataBearerTech {
        network_type: v[0],
        rat_mask: u32::from_le_bytes(v[1..5].try_into().unwrap()),
        so_mask: u32::from_le_bytes(v[5..9].try_into().unwrap()),
    })
}

pub fn parse_default_profile_num(msg: &Message) -> Option<u8> {
    match msg.tlv(0x01) {
        Some(&[idx]) => Some(idx),
        _ => None,
    }
}

pub fn parse_profile_settings(profile_type: u8, profile_index: u8, msg: &Message) -> WdsProfileInfo {
    let lte_qos = msg.tlv(0x2e).and_then(|v| {
        if v.len() < 17 {
            return None;
        }
        let u32_at = |o: usize| u32::from_le_bytes(v[o..o + 4].try_into().unwrap());
        Some(LteQosParameters {
            qci: v[0],
            guaranteed_dl_bps: u32_at(1),
            max_dl_bps: u32_at(5),
            guaranteed_ul_bps: u32_at(9),
            max_ul_bps: u32_at(13),
        })
    });
    WdsProfileInfo {
        profile_type,
        profile_index,
        name: clean_ascii_tlv(msg, 0x10),
        apn: clean_ascii_tlv(msg, 0x14),
        pdp_type: match msg.tlv(0x11) {
            Some(&[t]) => Some(t),
            _ => None,
        },
        lte_qos,
    }
}

pub fn parse_qos_network_status(msg: &Message) -> Option<bool> {
    match msg.tlv(0x01) {
        Some(&[v]) => Some(v != 0),
        _ => None,
    }
}

pub fn parse_current_settings(msg: &Message) -> WdsSessionInfo {
    let profile_id = match msg.tlv(0x1f) {
        Some(&[ptype, pidx]) => Some((ptype, pidx)),
        _ => None,
    };
    let ipv4_prefix = ipv4_tlv(msg, 0x21).map(|mask| u32::from(mask).leading_ones() as u8);
    let ipv4_dns = [0x15, 0x16]
        .iter()
        .filter_map(|&t| ipv4_tlv(msg, t))
        .filter(|ip| !ip.is_unspecified())
        .collect();
    let ipv6_dns = [0x27, 0x28]
        .iter()
        .filter_map(|&t| ipv6_tlv(msg, t))
        .filter(|ip| !ip.is_unspecified())
        .collect();
    let mtu = msg.tlv(0x29).and_then(|v| {
        (v.len() == 4).then(|| u32::from_le_bytes(v.try_into().unwrap()))
    });
    let pdp_type = match msg.tlv(0x11) {
        Some(&[t]) => Some(t),
        _ => None,
    };
    let ip_family = match msg.tlv(0x2b) {
        Some(&[f]) => Some(f),
        _ => None,
    };
    let ext_tech = msg.tlv(0x2d).and_then(|v| {
        (v.len() == 2).then(|| u16::from_le_bytes([v[0], v[1]]))
    });
    // TLV 0x17: traffic_class u8 + 4 * u32 LE bitrates + ... (33 bytes per libqmi).
    let granted_qos = msg.tlv(0x17).and_then(|v| {
        if v.len() < 17 {
            return None;
        }
        let u32_at = |o: usize| u32::from_le_bytes(v[o..o + 4].try_into().unwrap());
        Some(GrantedQos {
            traffic_class: v[0],
            max_ul_bps: u32_at(1),
            max_dl_bps: u32_at(5),
            guaranteed_ul_bps: u32_at(9),
            guaranteed_dl_bps: u32_at(13),
        })
    });
    WdsSessionInfo {
        profile_id,
        profile_name: clean_ascii_tlv(msg, 0x10),
        pdp_type,
        ip_family,
        ext_tech,
        apn: clean_ascii_tlv(msg, 0x14),
        ipv4_addr: ipv4_tlv(msg, 0x1e),
        ipv4_prefix,
        ipv4_gateway: ipv4_tlv(msg, 0x20),
        ipv4_dns,
        ipv6_addr: ipv6_with_prefix_tlv(msg, 0x25),
        ipv6_gateway: ipv6_with_prefix_tlv(msg, 0x26),
        ipv6_dns,
        mtu,
        data_bearer: None,
        channel_rates: None,
        granted_qos,
        active_profile: None,
        qos_supported: None,
        bound: false,
        note: None,
    }
}

fn merge_settings(dst: &mut WdsSessionInfo, src: WdsSessionInfo) {
    if dst.profile_id.is_none() { dst.profile_id = src.profile_id; }
    if dst.profile_name.is_none() { dst.profile_name = src.profile_name; }
    if dst.pdp_type.is_none() { dst.pdp_type = src.pdp_type; }
    if dst.ip_family.is_none() { dst.ip_family = src.ip_family; }
    if dst.ext_tech.is_none() { dst.ext_tech = src.ext_tech; }
    if dst.apn.is_none() { dst.apn = src.apn; }
    if dst.ipv4_addr.is_none() { dst.ipv4_addr = src.ipv4_addr; }
    if dst.ipv4_prefix.is_none() { dst.ipv4_prefix = src.ipv4_prefix; }
    if dst.ipv4_gateway.is_none() { dst.ipv4_gateway = src.ipv4_gateway; }
    if dst.ipv4_dns.is_empty() { dst.ipv4_dns = src.ipv4_dns; }
    if dst.ipv6_addr.is_none() { dst.ipv6_addr = src.ipv6_addr; }
    if dst.ipv6_gateway.is_none() { dst.ipv6_gateway = src.ipv6_gateway; }
    if dst.ipv6_dns.is_empty() { dst.ipv6_dns = src.ipv6_dns; }
    if dst.mtu.is_none() { dst.mtu = src.mtu; }
    if dst.granted_qos.is_none() { dst.granted_qos = src.granted_qos; }
}

fn is_unavailable(err: &Error) -> bool {
    matches!(
        err,
        Error::Qmi(
            ERR_OUT_OF_CALL | ERR_INFO_UNAVAILABLE | ERR_NOT_SUPPORTED | ERR_INVALID_ARG | ERR_NO_ENTRY
        )
    )
}

fn try_bind_read_only(wds: &Client) -> bool {
    let mut ep = Vec::with_capacity(8);
    ep.extend_from_slice(&ENDPOINT_EMBEDDED.to_le_bytes());
    ep.extend_from_slice(&DEFAULT_IFACE.to_le_bytes());
    let mux_ok = wds
        .call(
            Message::request(BIND_MUX_DATA_PORT)
                .with(0x10, ep)
                .with(0x11, [DEFAULT_MUX_ID]),
            TIMEOUT,
        )
        .is_ok();
    let sub_ok = wds
        .call(
            Message::request(BIND_SUBSCRIPTION).with(0x01, SUBSCRIPTION_PRIMARY.to_le_bytes()),
            TIMEOUT,
        )
        .is_ok();
    mux_ok || sub_ok
}

/// Build a read-only WDS Get Current Settings (0x002D) request.
pub fn current_settings_request() -> Message {
    Message::request(GET_CURRENT_SETTINGS).with(0x10, REQ_DEFAULT_MASK.to_le_bytes())
}

/// Build a read-only WDS Get Default Profile Number (0x0049) request.
pub fn default_profile_num_request(profile_type: u8, family: u8) -> Message {
    Message::request(GET_DEFAULT_PROFILE_NUMBER).with(0x01, [profile_type, family])
}

/// Build a read-only WDS Get Profile Settings (0x002B) request.
pub fn profile_settings_request(profile_type: u8, profile_index: u8) -> Message {
    Message::request(GET_PROFILE_SETTINGS).with(0x01, [profile_type, profile_index])
}

/// Best-effort read-only query of WDS runtime settings (0x002D), channel rates (0x0023),
/// data bearer tech (0x0044), default/active profile settings (0x0049/0x002B), and QoS status (0x04/0x0027).
pub fn query_session_info() -> WdsSessionInfo {
    let wds = match Client::connect(service::WDS, LOOKUP_TIMEOUT) {
        Ok(c) => c,
        Err(e) => {
            return WdsSessionInfo {
                note: Some(format!("WDS unavailable: {e}")),
                ..WdsSessionInfo::default()
            };
        }
    };

    let mut info = WdsSessionInfo::default();
    let mut notes = Vec::new();
    let mut need_bind = false;

    match wds.call(current_settings_request(), TIMEOUT) {
        Ok(reply) => merge_settings(&mut info, parse_current_settings(&reply)),
        Err(e) if is_unavailable(&e) => need_bind = true,
        Err(e) => notes.push(format!("WDS 0x002D: {e}")),
    }

    match wds.call(Message::request(GET_CHANNEL_RATES), TIMEOUT) {
        Ok(reply) => match parse_channel_rates(&reply) {
            Ok(rates) => info.channel_rates = Some(rates),
            Err(e) => notes.push(format!("WDS 0x0023 parse: {e}")),
        },
        Err(e) if is_unavailable(&e) => need_bind = true,
        Err(e) => notes.push(format!("WDS 0x0023: {e}")),
    }

    match wds.call(Message::request(GET_CURRENT_DATA_BEARER_TECH), TIMEOUT) {
        Ok(reply) => info.data_bearer = parse_data_bearer_tech(&reply),
        Err(e) if is_unavailable(&e) => need_bind = true,
        Err(e) => notes.push(format!("WDS 0x0044: {e}")),
    }

    if need_bind && (info.channel_rates.is_none() || info.apn.is_none() || info.data_bearer.is_none()) {
        info.bound = try_bind_read_only(&wds);
        if info.bound {
            if info.apn.is_none() || info.mtu.is_none() {
                match wds.call(current_settings_request(), TIMEOUT) {
                    Ok(reply) => merge_settings(&mut info, parse_current_settings(&reply)),
                    Err(e) if !is_unavailable(&e) => notes.push(format!("WDS 0x002D (bound): {e}")),
                    Err(_) => {}
                }
            }
            if info.channel_rates.is_none() {
                match wds.call(Message::request(GET_CHANNEL_RATES), TIMEOUT) {
                    Ok(reply) => {
                        if let Ok(rates) = parse_channel_rates(&reply) {
                            info.channel_rates = Some(rates);
                        }
                    }
                    Err(e) if !is_unavailable(&e) => notes.push(format!("WDS 0x0023 (bound): {e}")),
                    Err(_) => {}
                }
            }
            if info.data_bearer.is_none() {
                match wds.call(Message::request(GET_CURRENT_DATA_BEARER_TECH), TIMEOUT) {
                    Ok(reply) => info.data_bearer = parse_data_bearer_tech(&reply),
                    Err(e) if !is_unavailable(&e) => notes.push(format!("WDS 0x0044 (bound): {e}")),
                    Err(_) => {}
                }
            }
        }
    }

    // Active profile ID from 0x002D, else default embedded 3GPP profile from 0x0049.
    let target_profile = info.profile_id.or_else(|| {
        match wds.call(default_profile_num_request(PROFILE_TYPE_3GPP, PROFILE_FAMILY_EMBEDDED), TIMEOUT) {
            Ok(reply) => parse_default_profile_num(&reply).map(|idx| (PROFILE_TYPE_3GPP, idx)),
            Err(e) if is_unavailable(&e) => None,
            Err(e) => {
                notes.push(format!("WDS 0x0049: {e}"));
                None
            }
        }
    });
    if let Some((ptype, pidx)) = target_profile {
        match wds.call(profile_settings_request(ptype, pidx), TIMEOUT) {
            Ok(reply) => info.active_profile = Some(parse_profile_settings(ptype, pidx, &reply)),
            Err(e) if is_unavailable(&e) => {}
            Err(e) => notes.push(format!("WDS 0x002B ({ptype}/{pidx}): {e}")),
        }
    }

    // Optional read-only QMI QoS (0x04) network status query (never fatal).
    if let Ok(qos) = Client::connect(service::QOS, Duration::from_millis(800)) {
        if let Ok(reply) = qos.call(Message::request(QOS_GET_NETWORK_STATUS), Duration::from_secs(2)) {
            info.qos_supported = parse_qos_network_status(&reply);
        }
    }

    if !notes.is_empty() {
        info.note = Some(notes.join("; "));
    } else if !info.has_data() {
        info.note = Some("Not reported / requires active bound session".to_owned());
    }
    info
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_channel_rates_and_formats_bps() {
        let mut payload = Vec::new();
        payload.extend_from_slice(&50_000_000u32.to_le_bytes()); // TX 50 Mbps
        payload.extend_from_slice(&450_000_000u32.to_le_bytes()); // RX 450 Mbps
        payload.extend_from_slice(&150_000_000u32.to_le_bytes()); // Max TX 150 Mbps
        payload.extend_from_slice(&1_200_000_000u32.to_le_bytes()); // Max RX 1.20 Gbps
        let msg = Message::response(1, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, payload);
        let r = parse_channel_rates(&msg).unwrap();
        assert_eq!(r.tx_bps, 50_000_000);
        assert_eq!(r.rx_bps, 450_000_000);
        assert_eq!(r.max_tx_bps, 150_000_000);
        assert_eq!(r.max_rx_bps, 1_200_000_000);
        assert_eq!(format_bps(r.max_rx_bps), "1.20 Gbps");
        assert_eq!(format_bps(r.rx_bps), "450.0 Mbps");
        assert_eq!(format_bps(512_000), "512.0 kbps");
        assert_eq!(format_bps(0), "0 bps");

        let bad = Message::response(2, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, [1, 2, 3]);
        assert!(matches!(parse_channel_rates(&bad), Err(Error::Malformed(_))));
    }

    #[test]
    fn parses_current_settings_ip_profile_and_granted_qos() {
        let mut qos = vec![0u8; 33];
        qos[0] = 3; // interactive
        qos[1..5].copy_from_slice(&100_000_000u32.to_le_bytes());
        qos[5..9].copy_from_slice(&500_000_000u32.to_le_bytes());
        qos[9..13].copy_from_slice(&10_000_000u32.to_le_bytes());
        qos[13..17].copy_from_slice(&50_000_000u32.to_le_bytes());

        let mut v6 = [0u8; 17];
        v6[0] = 0x24; v6[1] = 0x0e; v6[15] = 0x01; v6[16] = 64;

        let msg = Message::response(1, GET_CURRENT_SETTINGS)
            .with_ok_result()
            .with(0x10, b"ChinaTelecom")
            .with(0x11, [3u8]) // IPv4v6
            .with(0x14, b"ctnet")
            .with(0x15, [1, 1, 1, 1])
            .with(0x17, qos)
            .with(0x1e, [5, 0, 64, 10]) // 10.64.0.5 LE
            .with(0x1f, [0u8, 1u8]) // 3GPP profile 1
            .with(0x21, [0xf8, 0xff, 0xff, 0xff]) // /29
            .with(0x25, v6)
            .with(0x29, 1492u32.to_le_bytes())
            .with(0x2b, [4u8]) // IPv4
            .with(0x2d, 34944u16.to_le_bytes()); // EPC

        let info = parse_current_settings(&msg);
        assert!(info.has_data());
        assert_eq!(info.profile_id, Some((0, 1)));
        assert_eq!(info.profile_name.as_deref(), Some("ChinaTelecom"));
        assert_eq!(info.pdp_type, Some(3));
        assert_eq!(info.apn.as_deref(), Some("ctnet"));
        assert_eq!(info.ipv4_addr, Some(Ipv4Addr::new(10, 64, 0, 5)));
        assert_eq!(info.ipv4_prefix, Some(29));
        assert_eq!(info.ipv4_dns, vec![Ipv4Addr::new(1, 1, 1, 1)]);
        assert_eq!(info.ipv6_addr.unwrap().1, 64);
        assert_eq!(info.mtu, Some(1492));
        assert_eq!(info.ip_family, Some(4));
        assert_eq!(ext_tech_name(info.ext_tech.unwrap()), "EPC (LTE/NR)");
        let q = info.granted_qos.unwrap();
        assert_eq!(q.traffic_class, 3);
        assert_eq!(traffic_class_name(q.traffic_class), "Interactive");
        assert_eq!(q.max_ul_bps, 100_000_000);
        assert_eq!(q.max_dl_bps, 500_000_000);

        let req = current_settings_request();
        assert_eq!(req.id, GET_CURRENT_SETTINGS);
        assert_eq!(req.tlv(0x10), Some(&REQ_DEFAULT_MASK.to_le_bytes()[..]));
    }

    #[test]
    fn parses_profile_lte_qos_qci_bearer_and_qos_status() {
        let mut lte_qos = Vec::new();
        lte_qos.push(9u8); // QCI 9 (default non-GBR internet bearer)
        lte_qos.extend_from_slice(&0u32.to_le_bytes()); // GBR DL
        lte_qos.extend_from_slice(&1_000_000_000u32.to_le_bytes()); // MBR DL 1.00 Gbps
        lte_qos.extend_from_slice(&0u32.to_le_bytes()); // GBR UL
        lte_qos.extend_from_slice(&150_000_000u32.to_le_bytes()); // MBR UL 150 Mbps

        let prof_msg = Message::response(1, GET_PROFILE_SETTINGS)
            .with_ok_result()
            .with(0x10, b"internet")
            .with(0x11, [3u8])
            .with(0x14, b"ctnet")
            .with(0x2e, lte_qos);
        let p = parse_profile_settings(0, 1, &prof_msg);
        assert_eq!(p.name.as_deref(), Some("internet"));
        assert_eq!(p.apn.as_deref(), Some("ctnet"));
        let lq = p.lte_qos.unwrap();
        assert_eq!(lq.qci, 9);
        assert_eq!(lq.max_dl_bps, 1_000_000_000);
        assert_eq!(lq.max_ul_bps, 150_000_000);

        let mut bearer_tlv = vec![2u8]; // 3GPP
        bearer_tlv.extend_from_slice(&(1u32 << 10).to_le_bytes()); // 5GNR
        bearer_tlv.extend_from_slice(&0u32.to_le_bytes());
        let b_msg = Message::response(2, GET_CURRENT_DATA_BEARER_TECH)
            .with_ok_result()
            .with(0x01, bearer_tlv);
        let b = parse_data_bearer_tech(&b_msg).unwrap();
        assert_eq!(b.describe(), "3GPP / 5GNR");

        let def_msg = Message::response(3, GET_DEFAULT_PROFILE_NUMBER)
            .with_ok_result()
            .with(0x01, [2u8]);
        assert_eq!(parse_default_profile_num(&def_msg), Some(2));

        let qos_msg = Message::response(4, QOS_GET_NETWORK_STATUS)
            .with_ok_result()
            .with(0x01, [1u8]);
        assert_eq!(parse_qos_network_status(&qos_msg), Some(true));
    }
}
