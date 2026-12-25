//! QMI DMS (0x02): Band Capabilities (0x0045), Operating Mode (0x002D),
//! and read-only Device/Firmware info (0x0021, 0x0022, 0x0023, 0x002C, 0x0051).

use std::time::Duration;

use crate::bands::{bands_to_mask_words, mask64_to_bands};
use crate::qmi::{Client, Error, Message};

pub const GET_MANUFACTURER: u16 = 0x0021;
pub const GET_MODEL: u16 = 0x0022;
pub const GET_REVISION: u16 = 0x0023;
pub const GET_HW_REVISION: u16 = 0x002c;
pub const GET_OPERATING_MODE: u16 = 0x002d;
pub const GET_BAND_CAPABILITIES: u16 = 0x0045;
/// Verified upstream libqmi ID for DMS Get Software Version (0x0054 is Bind Subscription).
pub const GET_SW_VERSION: u16 = 0x0051;
pub const BIND_SUBSCRIPTION: u16 = 0x0054;

// QMI DMS Bind Subscription (0x0054): TLV 0x01 is u32 LE (1 = primary / SIM 1, 2 = secondary / SIM 2).
pub const SUBSCRIPTION_PRIMARY: u32 = 1;
pub const SUBSCRIPTION_SECONDARY: u32 = 2;

const TIMEOUT: Duration = Duration::from_secs(5);

/// Build a DMS Bind Subscription (0x0054) request (TLV 0x01 = u32 LE 1 or 2).
pub fn bind_subscription_request(subscription: u32) -> Message {
    Message::request(BIND_SUBSCRIPTION).with(0x01, subscription.to_le_bytes())
}

/// Bind a DMS client to the requested subscription (1 = SIM 1, 2 = SIM 2).
pub fn bind_subscription(dms: &Client, subscription: u32) -> Result<(), Error> {
    dms.call(bind_subscription_request(subscription), TIMEOUT)
        .map(drop)
}

/// Bind a DMS client to SIM slot `1` or `2`.
pub fn bind_subscription_for_slot(dms: &Client, slot: u8) -> Result<(), Error> {
    let sub = match slot {
        1 => SUBSCRIPTION_PRIMARY,
        2 => SUBSCRIPTION_SECONDARY,
        _ => return Err(Error::InvalidInput(format!("SIM slot must be 1 or 2, got {slot}"))),
    };
    bind_subscription(dms, sub)
}

/// Read-only modem hardware and firmware version strings from DMS.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ModemDeviceInfo {
    /// DMS 0x0021 TLV 0x01.
    pub manufacturer: Option<String>,
    /// DMS 0x0022 TLV 0x01.
    pub model: Option<String>,
    /// DMS 0x0023 TLV 0x01 (baseband/AMSS revision).
    pub revision: Option<String>,
    /// DMS 0x002C TLV 0x01.
    pub hw_revision: Option<String>,
    /// DMS 0x0051 TLV 0x01.
    pub sw_version: Option<String>,
}

impl ModemDeviceInfo {
    pub fn is_empty(&self) -> bool {
        self.manufacturer.is_none()
            && self.model.is_none()
            && self.revision.is_none()
            && self.hw_revision.is_none()
            && self.sw_version.is_none()
    }
}

/// Extract a printable ASCII/UTF-8 string from mandatory DMS string TLV 0x01.
pub fn parse_string_tlv01(msg: &Message) -> Option<String> {
    let raw = msg.tlv(0x01)?;
    let s = std::str::from_utf8(raw).ok()?;
    let cleaned: String = s
        .trim_matches(|c: char| c == '\0' || c.is_whitespace())
        .chars()
        .filter(|c| !c.is_control())
        .collect();
    let trimmed = cleaned.trim();
    (!trimmed.is_empty()).then(|| trimmed.to_owned())
}

/// Hardware-supported bands reported by DMS Get Band Capabilities (0x0045).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct BandCapabilities {
    /// TLV 0x01: legacy GSM/WCDMA/CDMA/TDSCDMA band capability bitmask.
    pub legacy_mask: u64,
    /// TLV 0x10: LTE band capability bitmask (bands 1..=64).
    pub lte_mask_64: u64,
    /// Union of TLV 0x10 and TLV 0x12 (Extended LTE), sorted and deduplicated.
    pub lte_bands: Vec<u16>,
    /// TLV 0x13: NR5G band capability list, sorted and deduplicated.
    pub nr5g_bands: Vec<u16>,
}

impl BandCapabilities {
    pub fn lte_ext_mask(&self) -> [u64; 4] {
        bands_to_mask_words::<4>(&self.lte_bands)
    }

    pub fn nr5g_mask(&self) -> [u64; 8] {
        bands_to_mask_words::<8>(&self.nr5g_bands)
    }
}

/// Parse a `u16` length-prefixed array of `u16` band numbers (DMS TLV 0x12 / 0x13).
fn parse_u16_band_array(buf: &[u8]) -> Result<Vec<u16>, Error> {
    if buf.len() < 2 {
        return Err(Error::Malformed("short DMS band array length"));
    }
    let count = u16::from_le_bytes([buf[0], buf[1]]) as usize;
    let expected = 2 + count * 2;
    if buf.len() < expected {
        return Err(Error::Malformed("truncated DMS band array"));
    }
    let mut bands = Vec::with_capacity(count);
    for i in 0..count {
        let off = 2 + i * 2;
        let b = u16::from_le_bytes([buf[off], buf[off + 1]]);
        if b > 0 {
            bands.push(b);
        }
    }
    Ok(bands)
}

pub fn parse_band_capabilities(msg: &Message) -> Result<BandCapabilities, Error> {
    let legacy_mask = match msg.tlv(0x01) {
        Some(b) if b.len() == 8 => u64::from_le_bytes(b.try_into().unwrap()),
        _ => 0,
    };
    let lte_mask_64 = match msg.tlv(0x10) {
        Some(b) if b.len() == 8 => u64::from_le_bytes(b.try_into().unwrap()),
        _ => 0,
    };
    let mut lte_bands = mask64_to_bands(lte_mask_64);
    if let Some(ext) = msg.tlv(0x12) {
        let ext_bands = parse_u16_band_array(ext)?;
        lte_bands.extend(ext_bands);
    }
    lte_bands.sort_unstable();
    lte_bands.dedup();

    let mut nr5g_bands = match msg.tlv(0x13) {
        Some(nr) => parse_u16_band_array(nr)?,
        None => Vec::new(),
    };
    nr5g_bands.sort_unstable();
    nr5g_bands.dedup();

    Ok(BandCapabilities {
        legacy_mask,
        lte_mask_64,
        lte_bands,
        nr5g_bands,
    })
}

pub fn operating_mode_name(mode: u8) -> &'static str {
    match mode {
        0 => "Online",
        1 => "Low Power (Airplane)",
        2 => "Factory Test",
        3 => "Offline",
        4 => "Resetting",
        5 => "Shutting Down",
        6 => "Persistent Low Power",
        7 => "Mode Only Low Power",
        _ => "Unknown",
    }
}

pub fn parse_operating_mode(msg: &Message) -> Option<u8> {
    match msg.tlv(0x01) {
        Some(&[m]) => Some(m),
        _ => None,
    }
}

pub fn get_band_capabilities(dms: &Client) -> Result<BandCapabilities, Error> {
    let reply = dms.call(Message::request(GET_BAND_CAPABILITIES), TIMEOUT)?;
    parse_band_capabilities(&reply)
}

pub fn get_operating_mode(dms: &Client) -> Result<Option<u8>, Error> {
    let reply = dms.call(Message::request(GET_OPERATING_MODE), TIMEOUT)?;
    Ok(parse_operating_mode(&reply))
}

fn query_string(dms: &Client, msg_id: u16, label: &str, warnings: &mut Vec<String>) -> Option<String> {
    match dms.call(Message::request(msg_id), TIMEOUT) {
        Ok(reply) => parse_string_tlv01(&reply),
        Err(Error::Qmi(crate::qmi::ERR_NOT_SUPPORTED | crate::qmi::ERR_INFO_UNAVAILABLE)) => None,
        Err(e) => {
            warnings.push(format!("DMS {label} ({msg_id:#06x}): {e}"));
            None
        }
    }
}

/// Best-effort read-only query of manufacturer, model, baseband revision, HW revision, and SW version.
pub fn get_device_info(dms: &Client) -> (ModemDeviceInfo, Vec<String>) {
    let mut warnings = Vec::new();
    let info = ModemDeviceInfo {
        manufacturer: query_string(dms, GET_MANUFACTURER, "manufacturer", &mut warnings),
        model: query_string(dms, GET_MODEL, "model", &mut warnings),
        revision: query_string(dms, GET_REVISION, "revision", &mut warnings),
        hw_revision: query_string(dms, GET_HW_REVISION, "hw_rev", &mut warnings),
        sw_version: query_string(dms, GET_SW_VERSION, "sw_version", &mut warnings),
    };
    (info, warnings)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn encode_u16_list(bands: &[u16]) -> Vec<u8> {
        let mut out = Vec::with_capacity(2 + bands.len() * 2);
        out.extend_from_slice(&(bands.len() as u16).to_le_bytes());
        for b in bands {
            out.extend_from_slice(&b.to_le_bytes());
        }
        out
    }

    #[test]
    fn parses_device_version_strings() {
        let mfr = Message::response(1, GET_MANUFACTURER)
            .with_ok_result()
            .with(0x01, b"QUALCOMM INCORPORATED\0");
        assert_eq!(parse_string_tlv01(&mfr).as_deref(), Some("QUALCOMM INCORPORATED"));

        let sw = Message::response(2, GET_SW_VERSION)
            .with_ok_result()
            .with(0x01, b"  MPSS.DE.7.0-01234\r\n");
        assert_eq!(parse_string_tlv01(&sw).as_deref(), Some("MPSS.DE.7.0-01234"));

        let empty = Message::response(3, GET_MODEL).with_ok_result().with(0x01, b"\0\0 ");
        assert_eq!(parse_string_tlv01(&empty), None);

        let missing = Message::response(4, GET_REVISION).with_ok_result();
        assert_eq!(parse_string_tlv01(&missing), None);

        assert_eq!(GET_SW_VERSION, 0x0051);
        assert_ne!(GET_SW_VERSION, 0x0054);
    }

    #[test]
    fn parses_band_capabilities() {
        let legacy: u64 = 0x0040_0080;
        let lte64: u64 = (1 << 0) | (1 << 2) | (1 << 40); // B1, B3, B41
        let ext_lte = encode_u16_list(&[3, 41, 66, 71]);
        let nr = encode_u16_list(&[78, 1, 28, 41, 79, 78]);

        let msg = Message::response(1, GET_BAND_CAPABILITIES)
            .with_ok_result()
            .with(0x01, legacy.to_le_bytes())
            .with(0x10, lte64.to_le_bytes())
            .with(0x12, ext_lte)
            .with(0x13, nr);

        let caps = parse_band_capabilities(&msg).unwrap();
        assert_eq!(caps.legacy_mask, legacy);
        assert_eq!(caps.lte_mask_64, lte64);
        assert_eq!(caps.lte_bands, vec![1, 3, 41, 66, 71]);
        assert_eq!(caps.nr5g_bands, vec![1, 28, 41, 78, 79]);

        let lte_mask = caps.lte_ext_mask();
        assert_eq!(lte_mask[0], (1 << 0) | (1 << 2) | (1 << 40));
        assert_eq!(lte_mask[1], (1 << (66 - 65)) | (1 << (71 - 65)));
    }

    #[test]
    fn rejects_truncated_band_array() {
        let msg = Message::response(1, GET_BAND_CAPABILITIES)
            .with_ok_result()
            .with(0x13, [3, 0, 1, 0]);
        assert!(matches!(parse_band_capabilities(&msg), Err(Error::Malformed(_))));
    }

    #[test]
    fn parses_operating_mode() {
        let msg = Message::response(2, GET_OPERATING_MODE).with_ok_result().with(0x01, [0]);
        assert_eq!(parse_operating_mode(&msg), Some(0));
        assert_eq!(operating_mode_name(0), "Online");
        assert_eq!(operating_mode_name(1), "Low Power (Airplane)");
    }

    #[test]
    fn encodes_dms_bind_subscription_0x0054() {
        let p = bind_subscription_request(SUBSCRIPTION_PRIMARY);
        assert_eq!(p.id, 0x0054);
        assert_eq!(p.tlv(0x01), Some(&1u32.to_le_bytes()[..]));

        let s = bind_subscription_request(SUBSCRIPTION_SECONDARY);
        assert_eq!(s.id, 0x0054);
        assert_eq!(s.tlv(0x01), Some(&2u32.to_le_bytes()[..]));
    }
}
