//! Read-only QMI WDS (0x01) runtime settings (0x002D), channel rates (0x0023),
//! data bearer technology (0x0044), profile list/default/settings (0x002A / 0x0049 / 0x002B),
//! and QMI QoS (0x04) bind + status (0x002B / 0x002D / 0x002E / 0x0027).
//!
//! Strictly read-only: never modifies, starts, or stops any active data call or profile.
//! Client bind parameters match bixi/SM8750 dmail (`device.toml` + `dmail/src/{data,daemon,ims}.rs`):
//! `ep_type = 4 (EMBEDDED)`, `iface = 1`, `mux_id = 1`, `subscription = 1 (PRIMARY)`,
//! with separate IPv4 (4) and IPv6 (6) read-only WDS probes.
//!
//! Verified against upstream libqmi `qmi-service-wds.json`, `qmi-enums-wds.h`, and `qmi-service-qos.json`:
//! - Dynamic NR 5QI / 5GSM Session-AMBR and undocumented Qualcomm QoS flow getters
//!   (e.g. `QOS_GET_DEFAULT_QOS_FLOW`, `QOS_GET_QOS_INFO`, `QOS_GET_GRANTED_QOS`) are NOT
//!   defined in upstream libqmi `qmi-service-qos.json`, so no unverified message IDs are sent.
//! - Every WDS/QoS query records its outcome and raw TLV `tag:len` layout in `diagnostics`.

use std::net::{Ipv4Addr, Ipv6Addr};
use std::time::Duration;

use crate::qmi::{
    service, Client, Error, Message, ERR_INFO_UNAVAILABLE, ERR_INVALID_ARG, ERR_NOT_SUPPORTED,
    ERR_NO_ENTRY, ERR_NO_SUBSCRIPTION, ERR_OUT_OF_CALL, ERR_SESSION_INACTIVE, ERR_SESSION_INVALID,
};

// Verified QMI WDS (0x01) message IDs (upstream libqmi qmi-service-wds.json).
pub const GET_CHANNEL_RATES: u16 = 0x0023;
pub const GET_PROFILE_LIST: u16 = 0x002a;
pub const GET_PROFILE_SETTINGS: u16 = 0x002b;
pub const GET_CURRENT_SETTINGS: u16 = 0x002d;
pub const GET_CURRENT_DATA_BEARER_TECH: u16 = 0x0044;
pub const GET_DEFAULT_PROFILE_NUMBER: u16 = 0x0049;
pub const SET_IP_FAMILY: u16 = 0x004d;
pub const BIND_MUX_DATA_PORT: u16 = 0x00a2;
pub const BIND_SUBSCRIPTION: u16 = 0x00af;

// Verified QMI QoS (0x04) message IDs (upstream libqmi qmi-service-qos.json).
pub const QOS_GET_NETWORK_STATUS: u16 = 0x0027;
pub const QOS_BIND_MUX_DATA_PORT: u16 = 0x002b;
pub const QOS_BIND_SUBSCRIPTION: u16 = 0x002d;
pub const QOS_GET_BIND_SUBSCRIPTION: u16 = 0x002e;

// QMI_WDS_RATE_UNAVAILABLE (upstream libqmi qmi-enums-wds.h).
pub const RATE_UNAVAILABLE_32: u32 = u32::MAX;
pub const RATE_UNAVAILABLE: u64 = u64::MAX;
/// Sanity ceiling (1 Tbps) for guarding unverified extended channel rate TLV 0x10.
const RATE_SANITY_MAX_BPS: u64 = 1_000_000_000_000;

// QmiWdsIpFamily values (upstream libqmi qmi-enums-wds.h).
pub const IP_FAMILY_IPV4: u8 = 4;
pub const IP_FAMILY_IPV6: u8 = 6;

// QmiWdsRequestedSettings bits (upstream libqmi qmi-enums-wds.h).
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
pub const REQ_LEGACY_MASK: u32 = 0x0000_ffff;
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
pub const PROFILE_FAMILY_TETHERED: u8 = 1;

// Embedded IPA endpoint 1 (matches bixi/SM8750 dmail device.toml and daemon.rs).
pub const ENDPOINT_EMBEDDED: u32 = 4;
pub const DEFAULT_IFACE: u32 = 1;
pub const DEFAULT_MUX_ID: u8 = 1;
pub const SUBSCRIPTION_PRIMARY: u32 = 1;
pub const SUBSCRIPTION_SECONDARY: u32 = 2;

/// Map SIM slot (`1` or `2`) to `(mux_id, subscription)` matching dmail DSDS (`rmnet_data0/1`).
pub fn slot_mux_and_subscription(slot: u8) -> (u8, u32) {
    if slot == 2 {
        (2, SUBSCRIPTION_SECONDARY)
    } else {
        (DEFAULT_MUX_ID, SUBSCRIPTION_PRIMARY)
    }
}

const MAX_PROFILE_SCAN: usize = 16;
const LOOKUP_TIMEOUT: Duration = Duration::from_secs(2);
const TIMEOUT: Duration = Duration::from_secs(4);

/// WDS 0x0023 Channel Rates (bits per second).
/// Supports legacy 32-bit TLV 0x01 (16B) and SM8750/SDX75 extended 64-bit TLV 0x10 (36B:
/// `u32 unit @ 0` + `4 x u64 @ 4,12,20,28`, unit 0=bps 1=kbps 2=Mbps 3=Gbps).
/// `u64::MAX` (or `u32::MAX` promoted from TLV 0x01) means unavailable per libqmi.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct ChannelRates {
    pub tx_bps: u64,
    pub rx_bps: u64,
    pub max_tx_bps: u64,
    pub max_rx_bps: u64,
    pub extended: bool,
    pub ext_unit: Option<u32>,
}

impl ChannelRates {
    pub fn has_valid_max(&self) -> bool {
        is_valid_rate(self.max_rx_bps) || is_valid_rate(self.max_tx_bps)
    }

    pub fn has_valid_any(&self) -> bool {
        self.has_valid_max() || is_valid_rate(self.rx_bps) || is_valid_rate(self.tx_bps)
    }

    pub fn is_sane(&self) -> bool {
        [self.tx_bps, self.rx_bps, self.max_tx_bps, self.max_rx_bps]
            .into_iter()
            .all(|v| v == RATE_UNAVAILABLE || v <= RATE_SANITY_MAX_BPS)
    }
}

fn is_valid_rate(bps: u64) -> bool {
    bps != 0 && bps != RATE_UNAVAILABLE
}

fn promote_u32_rate(bps: u32) -> u64 {
    if bps == RATE_UNAVAILABLE_32 {
        RATE_UNAVAILABLE
    } else {
        u64::from(bps)
    }
}

/// WDS 0x002D TLV 0x17 UMTS Granted QoS / 0x002B TLV 0x17 UMTS Requested QoS (bitrate subset).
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

/// WDS 0x002A profile list entry.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WdsProfileEntry {
    pub profile_type: u8,
    pub profile_index: u8,
    pub name: String,
}

/// WDS 0x0044 Current/Last Data Bearer Technology.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DataBearerTech {
    pub network_type: u8,
    pub rat_mask: u32,
    pub so_mask: u32,
    pub is_last: bool,
}

impl DataBearerTech {
    pub fn describe(&self) -> String {
        let base = match self.network_type {
            2 => {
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
        };
        if self.is_last {
            format!("{base} (last)")
        } else {
            base
        }
    }
}

/// Read-only WDS 0x002B profile snapshot (including LTE QoS QCI TLV 0x2E and UMTS QoS TLV 0x17).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WdsProfileInfo {
    pub profile_type: u8,
    pub profile_index: u8,
    pub name: Option<String>,
    pub apn: Option<String>,
    pub pdp_type: Option<u8>,
    /// WDS 0x002B TLV 0x50 VLAN ID Type (`(start, end)`, verified in upstream libqmi).
    pub vlan_range: Option<(u16, u16)>,
    pub umts_qos: Option<GrantedQos>,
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
    pub qos_bound: bool,
    pub qos_bind_subscription: Option<u32>,
    /// Whether at least one temporary WDS client successfully bound mux/subscription.
    pub bound: bool,
    /// IP families whose bound WDS client completed `0x004D` cleanly.
    pub bound_ip_families: Vec<u8>,
    /// Per-query pure-ASCII diagnostic trace (results, error codes, and TLV tag:len layouts).
    pub diagnostics: Vec<String>,
    /// Optional human-readable ASCII note when data is unavailable or errors occurred (never fatal).
    pub note: Option<String>,
}

impl WdsSessionInfo {
    pub fn has_session_data(&self) -> bool {
        self.apn.is_some()
            || self.mtu.is_some()
            || self.ipv4_addr.is_some()
            || self.ipv6_addr.is_some()
            || self.data_bearer.is_some()
            || self.channel_rates.is_some()
            || self.granted_qos.is_some()
    }

    pub fn has_data(&self) -> bool {
        self.has_session_data() || self.active_profile.is_some()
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

pub fn format_qci(qci: u8) -> String {
    if qci == 0 {
        "0 (Network assigned)".to_owned()
    } else {
        format!("QCI {qci}")
    }
}

/// Format bits-per-second into human-readable Tbps / Gbps / Mbps / kbps / bps.
/// `RATE_UNAVAILABLE` (`u64::MAX`, or `u32::MAX` promoted from TLV 0x01) renders as `N/A`.
pub fn format_bps(bps: u64) -> String {
    if bps == RATE_UNAVAILABLE {
        "N/A".to_owned()
    } else if bps >= 1_000_000_000_000 {
        format!("{:.2} Tbps", bps as f64 / 1_000_000_000_000.0)
    } else if bps >= 1_000_000_000 {
        format!("{:.2} Gbps", bps as f64 / 1_000_000_000.0)
    } else if bps >= 1_000_000 {
        format!("{:.1} Mbps", bps as f64 / 1_000_000.0)
    } else if bps >= 1_000 {
        format!("{:.1} kbps", bps as f64 / 1_000.0)
    } else {
        format!("{bps} bps")
    }
}

/// Compact pure-ASCII TLV layout summary (`0x02:4,0x14:5,...`) for diagnostics.
pub fn tlv_layout(msg: &Message) -> String {
    let parts: Vec<String> = msg
        .tlvs()
        .map(|(tag, val)| format!("{tag:#04x}:{}", val.len()))
        .collect();
    if parts.is_empty() {
        "none".to_owned()
    } else {
        parts.join(",")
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

fn parse_umts_qos_tlv(v: &[u8]) -> Option<GrantedQos> {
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
}

fn format_compact_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Format raw hex dump of non-standard/vendor TLVs (e.g. WDS 0x002B 0x46/0x47/0x4b/0x50).
fn format_extra_tlvs(msg: &Message, known: &[u8]) -> Option<String> {
    let parts: Vec<String> = msg
        .tlvs()
        .filter(|(tag, val)| !known.contains(tag) && val.len() <= 40)
        .map(|(tag, val)| format!("{tag:#04x}={}", format_compact_hex(val)))
        .collect();
    (!parts.is_empty()).then(|| parts.join(" "))
}

fn channel_rate_unit(unit: u32) -> Option<(u64, &'static str)> {
    match unit {
        0 => Some((1, "bps")),
        1 => Some((1_000, "kbps")),
        2 => Some((1_000_000, "Mbps")),
        3 => Some((1_000_000_000, "Gbps")),
        _ => None,
    }
}

fn scale_ext_rate(raw: u64, scale: u64) -> u64 {
    if raw == RATE_UNAVAILABLE || raw == u64::from(RATE_UNAVAILABLE_32) {
        RATE_UNAVAILABLE
    } else {
        raw.saturating_mul(scale)
    }
}

/// Parse extended 64-bit WDS 0x0023 TLV 0x10 (36B verified on SM8750/SDX75):
/// - `0..4`:   `u32 LE unit` (`0`=bps, `1`=kbps, `2`=Mbps, `3`=Gbps)
/// - `4..12`:  `u64 LE current_tx`
/// - `12..20`: `u64 LE current_rx`
/// - `20..28`: `u64 LE max_tx`
/// - `28..36`: `u64 LE max_rx`
pub fn parse_channel_rates_ext(v: &[u8]) -> Option<ChannelRates> {
    if v.len() < 36 {
        return None;
    }
    let unit = u32::from_le_bytes(v[0..4].try_into().unwrap());
    let (scale, _) = channel_rate_unit(unit)?;
    let u64_at = |o: usize| u64::from_le_bytes(v[o..o + 8].try_into().unwrap());
    Some(ChannelRates {
        tx_bps: scale_ext_rate(u64_at(4), scale),
        rx_bps: scale_ext_rate(u64_at(12), scale),
        max_tx_bps: scale_ext_rate(u64_at(20), scale),
        max_rx_bps: scale_ext_rate(u64_at(28), scale),
        extended: true,
        ext_unit: Some(unit),
    })
}

/// Diagnostic dump of WDS 0x0023 TLV 0x10 (36B), retaining raw hex on unknown unit or short TLV.
fn describe_channel_rates_ext_raw(v: &[u8]) -> String {
    if v.len() < 36 {
        return format!("tlv0x10({}B)={}", v.len(), format_compact_hex(v));
    }
    let unit = u32::from_le_bytes(v[0..4].try_into().unwrap());
    let Some((_, unit_name)) = channel_rate_unit(unit) else {
        return format!(
            "tlv0x10({}B) unit={unit}(unknown) raw={}",
            v.len(),
            format_compact_hex(v)
        );
    };
    let u64_at = |o: usize| u64::from_le_bytes(v[o..o + 8].try_into().unwrap());
    format!(
        "tlv0x10({}B) unit={unit}({unit_name}) tx={} rx={} max_tx={} max_rx={}",
        v.len(),
        u64_at(4),
        u64_at(12),
        u64_at(20),
        u64_at(28),
    )
}

pub fn parse_channel_rates(msg: &Message) -> Result<ChannelRates, Error> {
    let legacy = msg.tlv(0x01).and_then(|v| {
        if v.len() < 16 {
            return None;
        }
        let u32_at = |o: usize| u32::from_le_bytes(v[o..o + 4].try_into().unwrap());
        Some(ChannelRates {
            tx_bps: promote_u32_rate(u32_at(0)),
            rx_bps: promote_u32_rate(u32_at(4)),
            max_tx_bps: promote_u32_rate(u32_at(8)),
            max_rx_bps: promote_u32_rate(u32_at(12)),
            extended: false,
            ext_unit: None,
        })
    });
    let ext = msg.tlv(0x10).and_then(parse_channel_rates_ext);

    if let Some(e) = ext {
        if e.is_sane() && (e.has_valid_any() || legacy.is_none()) {
            return Ok(e);
        }
    }
    if let Some(l) = legacy {
        return Ok(l);
    }
    if let Some(e) = ext {
        return Ok(e);
    }
    if msg.tlv(0x01).is_some() {
        Err(Error::Malformed("truncated WDS channel rates TLV 0x01"))
    } else if msg.tlv(0x10).is_some() {
        Err(Error::Malformed("truncated WDS channel rates TLV 0x10"))
    } else {
        Err(Error::Malformed("missing WDS channel rates TLV 0x01/0x10"))
    }
}

pub fn parse_data_bearer_tech(msg: &Message) -> Option<DataBearerTech> {
    let (v, is_last) = if let Some(cur) = msg.tlv(0x01) {
        (cur, false)
    } else {
        (msg.tlv(0x10)?, true)
    };
    if v.len() < 9 {
        return None;
    }
    Some(DataBearerTech {
        network_type: v[0],
        rat_mask: u32::from_le_bytes(v[1..5].try_into().unwrap()),
        so_mask: u32::from_le_bytes(v[5..9].try_into().unwrap()),
        is_last,
    })
}

pub fn parse_default_profile_num(msg: &Message) -> Option<u8> {
    match msg.tlv(0x01) {
        Some(&[idx]) => Some(idx),
        _ => None,
    }
}

/// Parse WDS Get Profile List (0x002A) response TLV 0x01.
pub fn parse_profile_list(msg: &Message) -> Vec<WdsProfileEntry> {
    let Some(raw) = msg.tlv(0x01) else {
        return Vec::new();
    };
    let Some((&count, mut rest)) = raw.split_first() else {
        return Vec::new();
    };
    let mut out = Vec::with_capacity(usize::from(count));
    for _ in 0..count {
        if rest.len() < 3 {
            break;
        }
        let profile_type = rest[0];
        let profile_index = rest[1];
        let name_len = usize::from(rest[2]);
        let Some(name_bytes) = rest.get(3..3 + name_len) else {
            break;
        };
        let name = String::from_utf8_lossy(name_bytes)
            .trim_matches('\0')
            .trim()
            .to_owned();
        out.push(WdsProfileEntry {
            profile_type,
            profile_index,
            name,
        });
        rest = &rest[3 + name_len..];
    }
    out
}

pub fn parse_profile_settings(profile_type: u8, profile_index: u8, msg: &Message) -> WdsProfileInfo {
    let vlan_range = msg.tlv(0x50).and_then(|v| {
        if v.len() < 4 {
            return None;
        }
        Some((
            u16::from_le_bytes([v[0], v[1]]),
            u16::from_le_bytes([v[2], v[3]]),
        ))
    });
    let umts_qos = msg.tlv(0x17).and_then(parse_umts_qos_tlv);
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
        vlan_range,
        umts_qos,
        lte_qos,
    }
}

pub fn parse_qos_network_status(msg: &Message) -> Option<bool> {
    match msg.tlv(0x01) {
        Some(&[v]) => Some(v != 0),
        _ => None,
    }
}

pub fn parse_qos_bind_subscription(msg: &Message) -> Option<u32> {
    match msg.tlv(0x10) {
        Some(&[a, b, c, d]) => Some(u32::from_le_bytes([a, b, c, d])),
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
    let granted_qos = msg.tlv(0x17).and_then(parse_umts_qos_tlv);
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
        granted_qos,
        ..WdsSessionInfo::default()
    }
}

fn merge_channel_rates(dst: &mut Option<ChannelRates>, src: ChannelRates) {
    match dst {
        None => *dst = Some(src),
        Some(cur) => {
            let mut upgraded = false;
            if !is_valid_rate(cur.max_rx_bps) && is_valid_rate(src.max_rx_bps) {
                cur.max_rx_bps = src.max_rx_bps;
                upgraded = true;
            }
            if !is_valid_rate(cur.max_tx_bps) && is_valid_rate(src.max_tx_bps) {
                cur.max_tx_bps = src.max_tx_bps;
                upgraded = true;
            }
            if !is_valid_rate(cur.rx_bps) && is_valid_rate(src.rx_bps) {
                cur.rx_bps = src.rx_bps;
                upgraded = true;
            }
            if !is_valid_rate(cur.tx_bps) && is_valid_rate(src.tx_bps) {
                cur.tx_bps = src.tx_bps;
                upgraded = true;
            }
            if upgraded && src.extended {
                cur.extended = true;
                cur.ext_unit = src.ext_unit;
            }
        }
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
    if let Some(rates) = src.channel_rates {
        merge_channel_rates(&mut dst.channel_rates, rates);
    }
    match (&dst.data_bearer, src.data_bearer) {
        (None, Some(b)) => dst.data_bearer = Some(b),
        (Some(cur), Some(b)) if cur.is_last && !b.is_last => dst.data_bearer = Some(b),
        _ => {}
    }
}

fn is_unavailable(err: &Error) -> bool {
    matches!(
        err,
        Error::Qmi(
            ERR_OUT_OF_CALL
                | ERR_INFO_UNAVAILABLE
                | ERR_NOT_SUPPORTED
                | ERR_INVALID_ARG
                | ERR_NO_ENTRY
                | ERR_SESSION_INACTIVE
                | ERR_SESSION_INVALID
                | ERR_NO_SUBSCRIPTION
        )
    )
}

fn endpoint_tlv(ep_type: u32, iface: u32) -> [u8; 8] {
    let mut ep = [0u8; 8];
    ep[0..4].copy_from_slice(&ep_type.to_le_bytes());
    ep[4..8].copy_from_slice(&iface.to_le_bytes());
    ep
}

/// Build a read-only WDS Bind Mux Data Port (0x00A2) request.
pub fn bind_mux_request(ep_type: u32, iface: u32, mux_id: u8) -> Message {
    Message::request(BIND_MUX_DATA_PORT)
        .with(0x10, endpoint_tlv(ep_type, iface))
        .with(0x11, [mux_id])
}

/// Build a read-only WDS Bind Subscription (0x00AF) request.
pub fn bind_subscription_request(subscription: u32) -> Message {
    Message::request(BIND_SUBSCRIPTION).with(0x01, subscription.to_le_bytes())
}

/// Build a read-only WDS Set IP Family (0x004D) request.
pub fn set_ip_family_request(family: u8) -> Message {
    Message::request(SET_IP_FAMILY).with(0x01, [family])
}

/// Build a read-only WDS Get Current Settings (0x002D) request.
pub fn current_settings_request_with_mask(mask: u32) -> Message {
    Message::request(GET_CURRENT_SETTINGS).with(0x10, mask.to_le_bytes())
}

/// Build a read-only WDS Get Current Settings (0x002D) request with default mask.
pub fn current_settings_request() -> Message {
    current_settings_request_with_mask(REQ_DEFAULT_MASK)
}

/// Build a read-only WDS Get Profile List (0x002A) request.
pub fn profile_list_request(profile_type: u8) -> Message {
    Message::request(GET_PROFILE_LIST).with(0x10, [profile_type])
}

/// Build a read-only WDS Get Default Profile Number (0x0049) request.
pub fn default_profile_num_request(profile_type: u8, family: u8) -> Message {
    Message::request(GET_DEFAULT_PROFILE_NUMBER).with(0x01, [profile_type, family])
}

/// Build a read-only WDS Get Profile Settings (0x002B) request.
pub fn profile_settings_request(profile_type: u8, profile_index: u8) -> Message {
    Message::request(GET_PROFILE_SETTINGS).with(0x01, [profile_type, profile_index])
}

/// Build a read-only QMI QoS Bind Mux Data Port (0x002B) request.
pub fn qos_bind_mux_request(ep_type: u32, iface: u32, mux_id: u8) -> Message {
    Message::request(QOS_BIND_MUX_DATA_PORT)
        .with(0x10, endpoint_tlv(ep_type, iface))
        .with(0x11, [mux_id])
}

/// Build a read-only QMI QoS Bind Subscription (0x002D) request.
pub fn qos_bind_subscription_request(subscription: u32) -> Message {
    Message::request(QOS_BIND_SUBSCRIPTION).with(0x01, subscription.to_le_bytes())
}

fn bind_wds_client(
    wds: &Client,
    mux_id: u8,
    subscription: u32,
    ip_family: u8,
    label: &str,
    diag: &mut Vec<String>,
) -> (bool, bool) {
    let mux_res = wds.call(
        bind_mux_request(ENDPOINT_EMBEDDED, DEFAULT_IFACE, mux_id),
        TIMEOUT,
    );
    let mux_ok = mux_res.is_ok();
    diag.push(match mux_res {
        Ok(_) => format!("{label} 0x00A2(ep={ENDPOINT_EMBEDDED},if={DEFAULT_IFACE},mux={mux_id}): OK"),
        Err(e) => format!("{label} 0x00A2(ep={ENDPOINT_EMBEDDED},if={DEFAULT_IFACE},mux={mux_id}): {e}"),
    });

    let sub_res = wds.call(bind_subscription_request(subscription), TIMEOUT);
    let sub_ok = sub_res.is_ok();
    diag.push(match sub_res {
        Ok(_) => format!("{label} 0x00AF(sub={subscription}): OK"),
        Err(e) => format!("{label} 0x00AF(sub={subscription}): {e}"),
    });

    let fam_res = wds.call(set_ip_family_request(ip_family), TIMEOUT);
    let fam_ok = fam_res.is_ok();
    diag.push(match fam_res {
        Ok(_) => format!("{label} 0x004D(fam={ip_family}): OK"),
        Err(e) => format!("{label} 0x004D(fam={ip_family}): {e}"),
    });

    (mux_ok || sub_ok, fam_ok)
}

fn probe_wds_client(
    wds: &Client,
    label: &str,
    info: &mut WdsSessionInfo,
    notes: &mut Vec<String>,
) {
    // WDS 0x002D Get Current Settings (retry legacy 0xFFFF mask if extended bits are rejected).
    let s_res = match wds.call(current_settings_request(), TIMEOUT) {
        Err(Error::Qmi(ERR_INVALID_ARG)) => {
            info.diagnostics
                .push(format!("{label} 0x002D(default): InvalidArgument, retry 0xFFFF"));
            wds.call(current_settings_request_with_mask(REQ_LEGACY_MASK), TIMEOUT)
        }
        other => other,
    };
    match s_res {
        Ok(reply) => {
            let extra = format_extra_tlvs(
                &reply,
                &[0x02, 0x10, 0x11, 0x14, 0x15, 0x16, 0x17, 0x1e, 0x1f, 0x20, 0x21, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2b, 0x2d],
            );
            if let Some(ex) = extra {
                info.diagnostics
                    .push(format!("{label} 0x002D: OK tlvs=[{}] extra=[{ex}]", tlv_layout(&reply)));
            } else {
                info.diagnostics
                    .push(format!("{label} 0x002D: OK tlvs=[{}]", tlv_layout(&reply)));
            }
            merge_settings(info, parse_current_settings(&reply));
        }
        Err(e) => {
            info.diagnostics.push(format!("{label} 0x002D: {e}"));
            if !is_unavailable(&e) {
                notes.push(format!("{label} 0x002D: {e}"));
            }
        }
    }

    // WDS 0x0023 Get Channel Rates.
    match wds.call(Message::request(GET_CHANNEL_RATES), TIMEOUT) {
        Ok(reply) => {
            let layout = tlv_layout(&reply);
            let ext_diag = reply.tlv(0x10).map(describe_channel_rates_ext_raw);
            match parse_channel_rates(&reply) {
                Ok(rates) => {
                    let src_tag = if rates.extended { "0x10" } else { "0x01" };
                    info.diagnostics.push(format!(
                        "{label} 0x0023({src_tag}): OK tx={} rx={} max_tx={} max_rx={} tlvs=[{layout}]",
                        format_bps(rates.tx_bps),
                        format_bps(rates.rx_bps),
                        format_bps(rates.max_tx_bps),
                        format_bps(rates.max_rx_bps),
                    ));
                    if let Some(ed) = ext_diag {
                        info.diagnostics.push(format!("{label} 0x0023 {ed}"));
                    }
                    merge_channel_rates(&mut info.channel_rates, rates);
                }
                Err(e) => {
                    info.diagnostics
                        .push(format!("{label} 0x0023: parse {e} tlvs=[{layout}]"));
                    if let Some(ed) = ext_diag {
                        info.diagnostics.push(format!("{label} 0x0023 {ed}"));
                    }
                    notes.push(format!("{label} 0x0023 parse: {e}"));
                }
            }
        }
        Err(e) => {
            info.diagnostics.push(format!("{label} 0x0023: {e}"));
            if !is_unavailable(&e) {
                notes.push(format!("{label} 0x0023: {e}"));
            }
        }
    }

    // WDS 0x0044 Get Current Data Bearer Technology.
    match wds.request(Message::request(GET_CURRENT_DATA_BEARER_TECH), TIMEOUT) {
        Ok(reply) => {
            let layout = tlv_layout(&reply);
            if let Some(bearer) = parse_data_bearer_tech(&reply) {
                match (&info.data_bearer, bearer) {
                    (None, b) => info.data_bearer = Some(b),
                    (Some(cur), b) if cur.is_last && !b.is_last => info.data_bearer = Some(b),
                    _ => {}
                }
            }
            match reply.result() {
                Ok(()) => info
                    .diagnostics
                    .push(format!("{label} 0x0044: OK tlvs=[{layout}]")),
                Err(e) => {
                    info.diagnostics
                        .push(format!("{label} 0x0044: {e} tlvs=[{layout}]"));
                    if !is_unavailable(&e) {
                        notes.push(format!("{label} 0x0044: {e}"));
                    }
                }
            }
        }
        Err(e) => {
            info.diagnostics.push(format!("{label} 0x0044: {e}"));
            if !is_unavailable(&e) {
                notes.push(format!("{label} 0x0044: {e}"));
            }
        }
    }
}

fn query_profile_info(wds: &Client, info: &mut WdsSessionInfo, notes: &mut Vec<String>) {
    let mut target_profile = info.profile_id;
    if target_profile.is_none() {
        for (family, fam_label) in [
            (PROFILE_FAMILY_EMBEDDED, "emb"),
            (PROFILE_FAMILY_TETHERED, "teth"),
        ] {
            match wds.call(default_profile_num_request(PROFILE_TYPE_3GPP, family), TIMEOUT) {
                Ok(reply) => {
                    let layout = tlv_layout(&reply);
                    if let Some(idx) = parse_default_profile_num(&reply) {
                        info.diagnostics.push(format!(
                            "WDS 0x0049(3GPP,{fam_label}): OK idx={idx} tlvs=[{layout}]"
                        ));
                        target_profile = Some((PROFILE_TYPE_3GPP, idx));
                        break;
                    }
                    info.diagnostics.push(format!(
                        "WDS 0x0049(3GPP,{fam_label}): OK empty tlvs=[{layout}]"
                    ));
                }
                Err(e) => {
                    info.diagnostics
                        .push(format!("WDS 0x0049(3GPP,{fam_label}): {e}"));
                    if !is_unavailable(&e) {
                        notes.push(format!("WDS 0x0049({fam_label}): {e}"));
                    }
                }
            }
        }
    }

    if let Some((ptype, pidx)) = target_profile {
        match wds.call(profile_settings_request(ptype, pidx), TIMEOUT) {
            Ok(reply) => {
                let layout = tlv_layout(&reply);
                let prof = parse_profile_settings(ptype, pidx, &reply);
                let extra = format_extra_tlvs(
                    &reply,
                    &[0x02, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f, 0x3e, 0x50, 0xdd, 0xde, 0xdf, 0xe0],
                );
                info.diagnostics.push(format!(
                    "WDS 0x002B({ptype}/{pidx}): OK qci={} tlvs=[{layout}]",
                    prof.lte_qos.map_or("-".to_owned(), |q| q.qci.to_string())
                ));
                if let Some(ex) = extra {
                    info.diagnostics
                        .push(format!("WDS 0x002B({ptype}/{pidx}) extra=[{ex}]"));
                }
                info.active_profile = Some(prof);
            }
            Err(e) => {
                info.diagnostics
                    .push(format!("WDS 0x002B({ptype}/{pidx}): {e}"));
                if !is_unavailable(&e) {
                    notes.push(format!("WDS 0x002B ({ptype}/{pidx}): {e}"));
                }
            }
        }
    }

    // If we know the active APN and still lack LTE QoS/profile match, scan 3GPP profile list (read-only).
    let apn_matches_active = match (&info.apn, &info.active_profile) {
        (Some(apn), Some(prof)) => prof
            .apn
            .as_deref()
            .map(|p| p.eq_ignore_ascii_case(apn))
            .unwrap_or(false),
        _ => false,
    };
    let need_list_scan = info.active_profile.is_none()
        || info.active_profile.as_ref().and_then(|p| p.lte_qos).is_none()
        || (!apn_matches_active && info.apn.is_some());
    if need_list_scan {
        if let Some(target_apn) = info.apn.clone() {
            match wds.call(profile_list_request(PROFILE_TYPE_3GPP), TIMEOUT) {
                Ok(reply) => {
                    let entries = parse_profile_list(&reply);
                    info.diagnostics.push(format!(
                        "WDS 0x002A(3GPP): OK count={} tlvs=[{}]",
                        entries.len(),
                        tlv_layout(&reply)
                    ));
                    for entry in entries.into_iter().take(MAX_PROFILE_SCAN) {
                        if Some((entry.profile_type, entry.profile_index)) == target_profile {
                            continue;
                        }
                        match wds.call(
                            profile_settings_request(entry.profile_type, entry.profile_index),
                            TIMEOUT,
                        ) {
                            Ok(preply) => {
                                let prof = parse_profile_settings(
                                    entry.profile_type,
                                    entry.profile_index,
                                    &preply,
                                );
                                let matches_apn = prof
                                    .apn
                                    .as_deref()
                                    .map(|p| p.eq_ignore_ascii_case(&target_apn))
                                    .unwrap_or(false);
                                if matches_apn {
                                    let extra = format_extra_tlvs(
                                        &preply,
                                        &[0x02, 0x10, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x1b, 0x1c, 0x1d, 0x1e, 0x1f, 0x20, 0x21, 0x22, 0x25, 0x26, 0x27, 0x28, 0x29, 0x2a, 0x2b, 0x2c, 0x2d, 0x2e, 0x2f, 0x3e, 0x50, 0xdd, 0xde, 0xdf, 0xe0],
                                    );
                                    info.diagnostics.push(format!(
                                        "WDS 0x002B({}/{},apn-match): OK qci={} tlvs=[{}]",
                                        entry.profile_type,
                                        entry.profile_index,
                                        prof.lte_qos.map_or("-".to_owned(), |q| q.qci.to_string()),
                                        tlv_layout(&preply)
                                    ));
                                    if let Some(ex) = extra {
                                        info.diagnostics.push(format!(
                                            "WDS 0x002B({}/{},apn-match) extra=[{ex}]",
                                            entry.profile_type, entry.profile_index
                                        ));
                                    }
                                    if prof.lte_qos.is_some() || info.active_profile.is_none() || !apn_matches_active {
                                        info.active_profile = Some(prof);
                                    }
                                    if info.active_profile.as_ref().and_then(|p| p.lte_qos).is_some() {
                                        break;
                                    }
                                }
                            }
                            Err(e) => {
                                info.diagnostics.push(format!(
                                    "WDS 0x002B({}/{}): {e}",
                                    entry.profile_type, entry.profile_index
                                ));
                            }
                        }
                    }
                }
                Err(e) => {
                    info.diagnostics.push(format!("WDS 0x002A(3GPP): {e}"));
                }
            }
        }
    }
}

fn query_qos_service(info: &mut WdsSessionInfo, mux_id: u8, subscription: u32) {
    let qos = match Client::connect(service::QOS, Duration::from_millis(800)) {
        Ok(c) => c,
        Err(e) => {
            info.diagnostics.push(format!("QOS connect: {e}"));
            return;
        }
    };

    let mux_res = qos.call(
        qos_bind_mux_request(ENDPOINT_EMBEDDED, DEFAULT_IFACE, mux_id),
        Duration::from_secs(2),
    );
    let mux_ok = mux_res.is_ok();
    info.diagnostics.push(match mux_res {
        Ok(_) => format!("QOS 0x002B(ep={ENDPOINT_EMBEDDED},if={DEFAULT_IFACE},mux={mux_id}): OK"),
        Err(e) => format!("QOS 0x002B(ep={ENDPOINT_EMBEDDED},if={DEFAULT_IFACE},mux={mux_id}): {e}"),
    });

    let sub_res = qos.call(
        qos_bind_subscription_request(subscription),
        Duration::from_secs(2),
    );
    let sub_ok = sub_res.is_ok();
    info.diagnostics.push(match sub_res {
        Ok(_) => format!("QOS 0x002D(sub={subscription}): OK"),
        Err(e) => format!("QOS 0x002D(sub={subscription}): {e}"),
    });
    info.qos_bound = mux_ok || sub_ok;

    match qos.call(Message::request(QOS_GET_BIND_SUBSCRIPTION), Duration::from_secs(2)) {
        Ok(reply) => {
            let layout = tlv_layout(&reply);
            info.qos_bind_subscription = parse_qos_bind_subscription(&reply);
            info.diagnostics.push(format!(
                "QOS 0x002E: OK sub={} tlvs=[{layout}]",
                info.qos_bind_subscription.map_or("-".to_owned(), |v| v.to_string())
            ));
        }
        Err(e) => info.diagnostics.push(format!("QOS 0x002E: {e}")),
    }

    match qos.call(Message::request(QOS_GET_NETWORK_STATUS), Duration::from_secs(2)) {
        Ok(reply) => {
            let layout = tlv_layout(&reply);
            info.qos_supported = parse_qos_network_status(&reply);
            info.diagnostics.push(format!(
                "QOS 0x0027: OK supported={} tlvs=[{layout}]",
                info.qos_supported.map_or("-".to_owned(), |v| v.to_string())
            ));
        }
        Err(e) => info.diagnostics.push(format!("QOS 0x0027: {e}")),
    }
}

/// Best-effort read-only query of WDS runtime settings (0x002D), channel rates (0x0023),
/// data bearer tech (0x0044), default/active profile settings (0x0049/0x002A/0x002B),
/// and bound QMI QoS (0x04) status (0x002B/0x002D/0x002E/0x0027).
pub fn query_session_info() -> WdsSessionInfo {
    query_wds_info_for_slot(1)
}

/// Slot-aware read-only WDS/QoS query (`slot=1` -> mux=1/sub=1, `slot=2` -> mux=2/sub=2).
pub fn query_wds_info_for_slot(slot: u8) -> WdsSessionInfo {
    let (mux_id, subscription) = slot_mux_and_subscription(slot);
    let wds4 = match Client::connect(service::WDS, LOOKUP_TIMEOUT) {
        Ok(c) => c,
        Err(e) => {
            return WdsSessionInfo {
                diagnostics: vec![format!("WDS connect: {e}")],
                note: Some(format!("WDS unavailable: {e}")),
                ..WdsSessionInfo::default()
            };
        }
    };

    let mut info = WdsSessionInfo::default();
    let mut notes = Vec::new();

    // 1) Bound IPv4 WDS probe (matches dmail DSDS on bixi: ep=4, iface=1, mux=1|2, sub=1|2, fam=4).
    let (b4_ok, f4_ok) = bind_wds_client(
        &wds4,
        mux_id,
        subscription,
        IP_FAMILY_IPV4,
        "WDSv4",
        &mut info.diagnostics,
    );
    if b4_ok {
        info.bound = true;
    }
    if f4_ok {
        info.bound_ip_families.push(IP_FAMILY_IPV4);
    }
    probe_wds_client(&wds4, "WDSv4", &mut info, &mut notes);

    // 2) Separate bound IPv6 WDS client probe (captures IPv6-only or dual-stack session/rates).
    if let Ok(wds6) = Client::connect(service::WDS, LOOKUP_TIMEOUT) {
        let (b6_ok, f6_ok) = bind_wds_client(
            &wds6,
            mux_id,
            subscription,
            IP_FAMILY_IPV6,
            "WDSv6",
            &mut info.diagnostics,
        );
        if b6_ok {
            info.bound = true;
        }
        if f6_ok {
            info.bound_ip_families.push(IP_FAMILY_IPV6);
        }
        probe_wds_client(&wds6, "WDSv6", &mut info, &mut notes);
    }

    // 3) Fallback unbound probe only if neither bound client returned session data.
    if !info.has_session_data() {
        if let Ok(wds_raw) = Client::connect(service::WDS, LOOKUP_TIMEOUT) {
            probe_wds_client(&wds_raw, "WDSraw", &mut info, &mut notes);
        }
    }

    // 4) Active/default/APN-matched profile settings (0x0049 / 0x002A / 0x002B).
    query_profile_info(&wds4, &mut info, &mut notes);

    // 5) Bound QMI QoS (0x04) status (verified upstream libqmi messages only).
    query_qos_service(&mut info, mux_id, subscription);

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
    fn parses_channel_rates_and_formats_bps_and_unavailable() {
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
        assert!(r.has_valid_max());
        assert_eq!(format_bps(r.max_rx_bps), "1.20 Gbps");
        assert_eq!(format_bps(r.rx_bps), "450.0 Mbps");
        assert_eq!(format_bps(512_000), "512.0 kbps");
        assert_eq!(format_bps(0), "0 bps");
        assert_eq!(format_bps(RATE_UNAVAILABLE), "N/A");
        assert_eq!(format_bps(promote_u32_rate(RATE_UNAVAILABLE_32)), "N/A");
        assert_eq!(format_bps(5_000_000_000), "5.00 Gbps");
        assert_eq!(format_bps(1_500_000_000_000), "1.50 Tbps");
        assert!(!r.extended);
        assert_eq!(r.ext_unit, None);

        let bad = Message::response(2, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, [1, 2, 3]);
        assert!(matches!(parse_channel_rates(&bad), Err(Error::Malformed(_))));
    }

    #[test]
    fn parses_extended_36b_channel_rates_and_prefers_over_zero_legacy() {
        let legacy_zero = vec![0u8; 16];
        // Real SM8750/SDX75 capture from bixi-qmi-menu-4:
        // unit=2 (Mbps), current_tx=0, current_rx=0, max_tx=1558 Mbps, max_rx=7570 Mbps.
        let ext: [u8; 36] = [
            0x02, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x16, 0x06, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
            0x92, 0x1d, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ];

        let msg = Message::response(1, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, legacy_zero.clone())
            .with(0x10, ext);
        let r = parse_channel_rates(&msg).unwrap();
        assert!(r.extended);
        assert_eq!(r.ext_unit, Some(2));
        assert_eq!(r.tx_bps, 0);
        assert_eq!(r.rx_bps, 0);
        assert_eq!(r.max_tx_bps, 1_558_000_000);
        assert_eq!(r.max_rx_bps, 7_570_000_000);
        assert_eq!(format_bps(r.max_tx_bps), "1.56 Gbps");
        assert_eq!(format_bps(r.max_rx_bps), "7.57 Gbps");

        assert_eq!(
            describe_channel_rates_ext_raw(&ext),
            "tlv0x10(36B) unit=2(Mbps) tx=0 rx=0 max_tx=1558 max_rx=7570"
        );

        // Sentinels (u64::MAX / u32::MAX) stay RATE_UNAVAILABLE without overflow, and all unit scales work.
        let mut sent_ext = Vec::with_capacity(36);
        sent_ext.extend_from_slice(&1u32.to_le_bytes()); // kbps
        sent_ext.extend_from_slice(&u64::MAX.to_le_bytes());
        sent_ext.extend_from_slice(&u64::from(u32::MAX).to_le_bytes());
        sent_ext.extend_from_slice(&500u64.to_le_bytes());
        sent_ext.extend_from_slice(&10_000u64.to_le_bytes());
        let sr = parse_channel_rates_ext(&sent_ext).unwrap();
        assert_eq!(sr.tx_bps, RATE_UNAVAILABLE);
        assert_eq!(sr.rx_bps, RATE_UNAVAILABLE);
        assert_eq!(sr.max_tx_bps, 500_000);
        assert_eq!(sr.max_rx_bps, 10_000_000);

        let mut bps_ext = Vec::with_capacity(36);
        bps_ext.extend_from_slice(&0u32.to_le_bytes()); // bps
        bps_ext.extend_from_slice(&123u64.to_le_bytes());
        bps_ext.extend_from_slice(&456u64.to_le_bytes());
        bps_ext.extend_from_slice(&789u64.to_le_bytes());
        bps_ext.extend_from_slice(&1_000u64.to_le_bytes());
        assert_eq!(parse_channel_rates_ext(&bps_ext).unwrap().max_rx_bps, 1_000);

        let mut gbps_ext = Vec::with_capacity(36);
        gbps_ext.extend_from_slice(&3u32.to_le_bytes()); // Gbps
        gbps_ext.extend_from_slice(&1u64.to_le_bytes());
        gbps_ext.extend_from_slice(&2u64.to_le_bytes());
        gbps_ext.extend_from_slice(&3u64.to_le_bytes());
        gbps_ext.extend_from_slice(&10u64.to_le_bytes());
        assert_eq!(parse_channel_rates_ext(&gbps_ext).unwrap().max_rx_bps, 10_000_000_000);

        // When TLV 0x10 has unknown unit (>3), fall back to TLV 0x01 and keep raw hex in diagnostics.
        let mut bad_unit_ext = Vec::with_capacity(36);
        bad_unit_ext.extend_from_slice(&9u32.to_le_bytes());
        bad_unit_ext.extend_from_slice(&100u64.to_le_bytes());
        bad_unit_ext.extend_from_slice(&200u64.to_le_bytes());
        bad_unit_ext.extend_from_slice(&300u64.to_le_bytes());
        bad_unit_ext.extend_from_slice(&400u64.to_le_bytes());
        let mut good_legacy = Vec::new();
        good_legacy.extend_from_slice(&10_000_000u32.to_le_bytes());
        good_legacy.extend_from_slice(&20_000_000u32.to_le_bytes());
        good_legacy.extend_from_slice(&50_000_000u32.to_le_bytes());
        good_legacy.extend_from_slice(&100_000_000u32.to_le_bytes());
        let fallback_msg = Message::response(2, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, good_legacy)
            .with(0x10, bad_unit_ext.clone());
        let fb = parse_channel_rates(&fallback_msg).unwrap();
        assert!(!fb.extended);
        assert_eq!(fb.max_rx_bps, 100_000_000);
        let bad_diag = describe_channel_rates_ext_raw(&bad_unit_ext);
        assert!(bad_diag.contains("unit=9(unknown)"));
        assert!(bad_diag.contains("raw=09000000"));

        // When TLV 0x10 is all zero, fall back cleanly to legacy TLV 0x01.
        let zero_ext_msg = Message::response(3, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, legacy_zero)
            .with(0x10, vec![0u8; 36]);
        let zr = parse_channel_rates(&zero_ext_msg).unwrap();
        assert!(!zr.extended);
        assert_eq!(zr.max_rx_bps, 0);
    }

    #[test]
    fn builds_bixi_bind_and_qos_requests_matching_dmail_and_libqmi() {
        let mux = bind_mux_request(ENDPOINT_EMBEDDED, DEFAULT_IFACE, DEFAULT_MUX_ID);
        assert_eq!(mux.id, 0x00a2);
        assert_eq!(mux.tlv(0x10), Some(&[4, 0, 0, 0, 1, 0, 0, 0][..]));
        assert_eq!(mux.tlv(0x11), Some(&[1][..]));

        let sub = bind_subscription_request(SUBSCRIPTION_PRIMARY);
        assert_eq!(sub.id, 0x00af);
        assert_eq!(sub.tlv(0x01), Some(&[1, 0, 0, 0][..]));

        let fam4 = set_ip_family_request(IP_FAMILY_IPV4);
        assert_eq!(fam4.id, 0x004d);
        assert_eq!(fam4.tlv(0x01), Some(&[4][..]));

        let fam6 = set_ip_family_request(IP_FAMILY_IPV6);
        assert_eq!(fam6.tlv(0x01), Some(&[6][..]));

        let qmux = qos_bind_mux_request(ENDPOINT_EMBEDDED, DEFAULT_IFACE, DEFAULT_MUX_ID);
        assert_eq!(qmux.id, 0x002b);
        assert_eq!(qmux.tlv(0x10), Some(&[4, 0, 0, 0, 1, 0, 0, 0][..]));
        assert_eq!(qmux.tlv(0x11), Some(&[1][..]));

        let qsub = qos_bind_subscription_request(SUBSCRIPTION_PRIMARY);
        assert_eq!(qsub.id, 0x002d);
        assert_eq!(qsub.tlv(0x01), Some(&[1, 0, 0, 0][..]));

        let qsub_reply = Message::response(1, QOS_GET_BIND_SUBSCRIPTION)
            .with_ok_result()
            .with(0x10, 1u32.to_le_bytes());
        assert_eq!(parse_qos_bind_subscription(&qsub_reply), Some(1));

        // Dual-SIM slot mapping: SIM 1 -> (mux=1, sub=1), SIM 2 -> (mux=2, sub=2).
        assert_eq!(slot_mux_and_subscription(1), (1, 1));
        assert_eq!(slot_mux_and_subscription(2), (2, 2));
        let (mux2, sub2) = slot_mux_and_subscription(2);
        let wds_mux2 = bind_mux_request(ENDPOINT_EMBEDDED, DEFAULT_IFACE, mux2);
        assert_eq!(wds_mux2.id, 0x00a2);
        assert_eq!(wds_mux2.tlv(0x11), Some(&[2][..]));
        let wds_sub2 = bind_subscription_request(sub2);
        assert_eq!(wds_sub2.id, 0x00af);
        assert_eq!(wds_sub2.tlv(0x01), Some(&2u32.to_le_bytes()[..]));
        let qos_mux2 = qos_bind_mux_request(ENDPOINT_EMBEDDED, DEFAULT_IFACE, mux2);
        assert_eq!(qos_mux2.id, 0x002b);
        assert_eq!(qos_mux2.tlv(0x11), Some(&[2][..]));
        let qos_sub2 = qos_bind_subscription_request(sub2);
        assert_eq!(qos_sub2.id, 0x002d);
        assert_eq!(qos_sub2.tlv(0x01), Some(&2u32.to_le_bytes()[..]));
    }

    #[test]
    fn merges_channel_rates_across_ip_families_ignoring_unavailable() {
        let mut dst = Some(ChannelRates {
            tx_bps: RATE_UNAVAILABLE,
            rx_bps: 0,
            max_tx_bps: RATE_UNAVAILABLE,
            max_rx_bps: 0,
            extended: false,
            ext_unit: None,
        });
        merge_channel_rates(
            &mut dst,
            ChannelRates {
                tx_bps: 10_000_000,
                rx_bps: 80_000_000,
                max_tx_bps: 150_000_000,
                max_rx_bps: 5_000_000_000,
                extended: true,
                ext_unit: Some(2),
            },
        );
        let merged = dst.unwrap();
        assert_eq!(merged.tx_bps, 10_000_000);
        assert_eq!(merged.rx_bps, 80_000_000);
        assert_eq!(merged.max_tx_bps, 150_000_000);
        assert_eq!(merged.max_rx_bps, 5_000_000_000);
        assert!(merged.extended);
        assert_eq!(merged.ext_unit, Some(2));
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
            .with(0x10, b"ChinaUnicom")
            .with(0x11, [3u8]) // IPv4v6
            .with(0x14, b"3gnet")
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
        assert_eq!(info.profile_name.as_deref(), Some("ChinaUnicom"));
        assert_eq!(info.pdp_type, Some(3));
        assert_eq!(info.apn.as_deref(), Some("3gnet"));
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

        let layout = tlv_layout(&msg);
        assert!(layout.contains("0x02:4"));
        assert!(layout.contains("0x17:33"));
        assert!(layout.contains("0x1f:2"));

        let req = current_settings_request();
        assert_eq!(req.id, GET_CURRENT_SETTINGS);
        assert_eq!(req.tlv(0x10), Some(&REQ_DEFAULT_MASK.to_le_bytes()[..]));
        let legacy = current_settings_request_with_mask(REQ_LEGACY_MASK);
        assert_eq!(legacy.tlv(0x10), Some(&0x0000_ffffu32.to_le_bytes()[..]));
    }

    #[test]
    fn parses_profile_list_lte_umts_qos_qci_bearer_and_qos_status() {
        let list_req = profile_list_request(PROFILE_TYPE_3GPP);
        assert_eq!(list_req.id, GET_PROFILE_LIST);
        assert_eq!(list_req.tlv(0x10), Some(&[0][..]));
        let mut raw_list = vec![2u8];
        raw_list.extend_from_slice(&[0, 1, 5]);
        raw_list.extend_from_slice(b"3gnet");
        raw_list.extend_from_slice(&[0, 2, 3]);
        raw_list.extend_from_slice(b"ims");
        let list_msg = Message::response(1, GET_PROFILE_LIST)
            .with_ok_result()
            .with(0x01, raw_list);
        let entries = parse_profile_list(&list_msg);
        assert_eq!(entries.len(), 2);
        assert_eq!(entries[0].profile_index, 1);
        assert_eq!(entries[0].name, "3gnet");

        let mut lte_qos = Vec::new();
        lte_qos.push(9u8); // QCI 9 (default non-GBR internet bearer)
        lte_qos.extend_from_slice(&0u32.to_le_bytes()); // GBR DL
        lte_qos.extend_from_slice(&1_000_000_000u32.to_le_bytes()); // MBR DL 1.00 Gbps
        lte_qos.extend_from_slice(&0u32.to_le_bytes()); // GBR UL
        lte_qos.extend_from_slice(&150_000_000u32.to_le_bytes()); // MBR UL 150 Mbps

        let mut umts_qos = vec![0u8; 33];
        umts_qos[0] = 4; // Background
        umts_qos[1..5].copy_from_slice(&50_000_000u32.to_le_bytes());
        umts_qos[5..9].copy_from_slice(&300_000_000u32.to_le_bytes());

        let prof_msg = Message::response(1, GET_PROFILE_SETTINGS)
            .with_ok_result()
            .with(0x10, b"internet")
            .with(0x11, [3u8])
            .with(0x14, b"3gnet")
            .with(0x17, umts_qos)
            .with(0x2e, lte_qos)
            .with(0x50, [10u8, 0, 20, 0]);
        let p = parse_profile_settings(0, 1, &prof_msg);
        assert_eq!(p.name.as_deref(), Some("internet"));
        assert_eq!(p.apn.as_deref(), Some("3gnet"));
        assert_eq!(p.vlan_range, Some((10, 20)));
        let lq = p.lte_qos.unwrap();
        assert_eq!(lq.qci, 9);
        assert_eq!(format_qci(lq.qci), "QCI 9");
        assert_eq!(format_qci(0), "0 (Network assigned)");
        assert_eq!(lq.max_dl_bps, 1_000_000_000);
        assert_eq!(lq.max_ul_bps, 150_000_000);
        assert_eq!(p.umts_qos.unwrap().max_dl_bps, 300_000_000);

        let mut bearer_tlv = vec![2u8]; // 3GPP
        bearer_tlv.extend_from_slice(&(1u32 << 10).to_le_bytes()); // 5GNR
        bearer_tlv.extend_from_slice(&0u32.to_le_bytes());
        let b_msg = Message::response(2, GET_CURRENT_DATA_BEARER_TECH)
            .with_ok_result()
            .with(0x01, bearer_tlv.clone());
        let b = parse_data_bearer_tech(&b_msg).unwrap();
        assert!(!b.is_last);
        assert_eq!(b.describe(), "3GPP / 5GNR");

        let last_msg = Message::response(2, GET_CURRENT_DATA_BEARER_TECH)
            .with_err_result(ERR_OUT_OF_CALL)
            .with(0x10, bearer_tlv);
        let b_last = parse_data_bearer_tech(&last_msg).unwrap();
        assert!(b_last.is_last);
        assert_eq!(b_last.describe(), "3GPP / 5GNR (last)");

        let def_msg = Message::response(3, GET_DEFAULT_PROFILE_NUMBER)
            .with_ok_result()
            .with(0x01, [2u8]);
        assert_eq!(parse_default_profile_num(&def_msg), Some(2));

        let qos_msg = Message::response(4, QOS_GET_NETWORK_STATUS)
            .with_ok_result()
            .with(0x01, [1u8]);
        assert_eq!(parse_qos_network_status(&qos_msg), Some(true));
    }

    #[test]
    fn unavailability_classifier_covers_session_errors() {
        assert!(is_unavailable(&Error::Qmi(ERR_OUT_OF_CALL)));
        assert!(is_unavailable(&Error::Qmi(ERR_SESSION_INACTIVE)));
        assert!(is_unavailable(&Error::Qmi(ERR_SESSION_INVALID)));
        assert!(is_unavailable(&Error::Qmi(ERR_NO_SUBSCRIPTION)));
        assert!(!is_unavailable(&Error::Timeout));
    }
}
