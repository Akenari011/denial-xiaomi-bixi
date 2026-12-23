//! Read-only QMI WDS (0x01) runtime settings (0x002D) and channel rates (0x0023).
//!
//! Note: Upstream libqmi `qmi-service-wds.json` and `qmi-service-qos.json` do NOT
//! expose LTE QCI, NR 5QI, or 5GSM Session-AMBR (those require baseband DIAG OTA
//! logs 0xB800 / 0xB0E2). This module strictly uses verified libqmi TLV IDs and
//! never modifies, starts, or stops any active data call.

use std::time::Duration;

use crate::qmi::{
    service, Client, Error, Message, ERR_INFO_UNAVAILABLE, ERR_INVALID_ARG, ERR_NOT_SUPPORTED,
    ERR_OUT_OF_CALL,
};

pub const GET_CHANNEL_RATES: u16 = 0x0023;
pub const GET_CURRENT_SETTINGS: u16 = 0x002d;
pub const BIND_MUX_DATA_PORT: u16 = 0x00a2;
pub const BIND_SUBSCRIPTION: u16 = 0x00af;

// QmiWdsRequestedSettings bits (verified from libqmi qmi-enums-wds.h).
pub const REQ_PROFILE_ID: u32 = 1 << 0;
pub const REQ_APN_NAME: u32 = 1 << 3;
pub const REQ_GRANTED_QOS: u32 = 1 << 5;
pub const REQ_MTU: u32 = 1 << 13;
pub const REQ_DEFAULT_MASK: u32 = REQ_PROFILE_ID | REQ_APN_NAME | REQ_GRANTED_QOS | REQ_MTU;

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

/// WDS 0x002D TLV 0x17 UMTS Granted QoS (subset of bitrate fields, 33-byte struct).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct GrantedQos {
    pub traffic_class: u8,
    pub max_ul_bps: u32,
    pub max_dl_bps: u32,
    pub guaranteed_ul_bps: u32,
    pub guaranteed_dl_bps: u32,
}

/// Combined read-only WDS session info snapshot.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct WdsSessionInfo {
    pub apn: Option<String>,
    pub mtu: Option<u32>,
    pub channel_rates: Option<ChannelRates>,
    pub granted_qos: Option<GrantedQos>,
    /// Whether the temporary client successfully bound mux/subscription.
    pub bound: bool,
    /// Optional human-readable ASCII note when data is unavailable (never fatal).
    pub note: Option<String>,
}

impl WdsSessionInfo {
    pub fn has_data(&self) -> bool {
        self.apn.is_some()
            || self.mtu.is_some()
            || self.channel_rates.is_some()
            || self.granted_qos.is_some()
    }
}

/// Format bits-per-second into human-readable Mbps / kbps / bps.
pub fn format_bps(bps: u32) -> String {
    if bps >= 1_000_000 {
        format!("{:.1} Mbps", bps as f64 / 1_000_000.0)
    } else if bps >= 1_000 {
        format!("{:.1} kbps", bps as f64 / 1_000.0)
    } else {
        format!("{bps} bps")
    }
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

pub fn parse_current_settings(msg: &Message) -> WdsSessionInfo {
    let apn = msg.tlv(0x14).and_then(|v| {
        let s = std::str::from_utf8(v).ok()?.trim_end_matches('\0').trim();
        (!s.is_empty() && s.is_ascii()).then(|| s.to_owned())
    });
    let mtu = msg.tlv(0x29).and_then(|v| {
        (v.len() == 4).then(|| u32::from_le_bytes(v.try_into().unwrap()))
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
        apn,
        mtu,
        channel_rates: None,
        granted_qos,
        bound: false,
        note: None,
    }
}

fn is_unavailable(err: &Error) -> bool {
    matches!(
        err,
        Error::Qmi(ERR_OUT_OF_CALL | ERR_INFO_UNAVAILABLE | ERR_NOT_SUPPORTED | ERR_INVALID_ARG)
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

/// Best-effort read-only query of WDS channel rates (0x0023) and runtime settings (0x002D).
/// First attempts unbound read; if unavailable/out-of-call, binds an ephemeral WDS client
/// to `mux_id=1` / `subscription=1` and retries once. Never returns a hard failure when the
/// modem has no bound session.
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
    let mut need_bind = false;

    match wds.call(current_settings_request(), TIMEOUT) {
        Ok(reply) => {
            info = parse_current_settings(&reply);
        }
        Err(e) if is_unavailable(&e) => need_bind = true,
        Err(e) => info.note = Some(format!("WDS 0x002D: {e}")),
    }

    match wds.call(Message::request(GET_CHANNEL_RATES), TIMEOUT) {
        Ok(reply) => {
            if let Ok(rates) = parse_channel_rates(&reply) {
                info.channel_rates = Some(rates);
            }
        }
        Err(e) if is_unavailable(&e) => need_bind = true,
        Err(e) => {
            if info.note.is_none() {
                info.note = Some(format!("WDS 0x0023: {e}"));
            }
        }
    }

    if need_bind && !info.has_data() {
        info.bound = try_bind_read_only(&wds);
        if info.bound {
            if let Ok(reply) = wds.call(current_settings_request(), TIMEOUT) {
                let parsed = parse_current_settings(&reply);
                info.apn = parsed.apn;
                info.mtu = parsed.mtu;
                info.granted_qos = parsed.granted_qos;
            }
            if let Ok(reply) = wds.call(Message::request(GET_CHANNEL_RATES), TIMEOUT) {
                if let Ok(rates) = parse_channel_rates(&reply) {
                    info.channel_rates = Some(rates);
                }
            }
        }
    }

    if !info.has_data() && info.note.is_none() {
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
        payload.extend_from_slice(&1_200_000_000u32.to_le_bytes()); // Max RX 1200 Mbps
        let msg = Message::response(1, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, payload);
        let r = parse_channel_rates(&msg).unwrap();
        assert_eq!(r.tx_bps, 50_000_000);
        assert_eq!(r.rx_bps, 450_000_000);
        assert_eq!(r.max_tx_bps, 150_000_000);
        assert_eq!(r.max_rx_bps, 1_200_000_000);
        assert_eq!(format_bps(r.max_rx_bps), "1200.0 Mbps");
        assert_eq!(format_bps(512_000), "512.0 kbps");
        assert_eq!(format_bps(0), "0 bps");

        let bad = Message::response(2, GET_CHANNEL_RATES)
            .with_ok_result()
            .with(0x01, [1, 2, 3]);
        assert!(matches!(parse_channel_rates(&bad), Err(Error::Malformed(_))));
    }

    #[test]
    fn parses_current_settings_and_granted_qos() {
        let mut qos = vec![0u8; 33];
        qos[0] = 3; // background
        qos[1..5].copy_from_slice(&100_000_000u32.to_le_bytes());
        qos[5..9].copy_from_slice(&500_000_000u32.to_le_bytes());
        qos[9..13].copy_from_slice(&0u32.to_le_bytes());
        qos[13..17].copy_from_slice(&0u32.to_le_bytes());
        let msg = Message::response(1, GET_CURRENT_SETTINGS)
            .with_ok_result()
            .with(0x14, b"ctnet")
            .with(0x17, qos)
            .with(0x29, 1492u32.to_le_bytes());
        let info = parse_current_settings(&msg);
        assert!(info.has_data());
        assert_eq!(info.apn.as_deref(), Some("ctnet"));
        assert_eq!(info.mtu, Some(1492));
        let q = info.granted_qos.unwrap();
        assert_eq!(q.traffic_class, 3);
        assert_eq!(q.max_ul_bps, 100_000_000);
        assert_eq!(q.max_dl_bps, 500_000_000);

        let req = current_settings_request();
        assert_eq!(req.id, GET_CURRENT_SETTINGS);
        assert_eq!(req.tlv(0x10), Some(&REQ_DEFAULT_MASK.to_le_bytes()[..]));
    }
}
