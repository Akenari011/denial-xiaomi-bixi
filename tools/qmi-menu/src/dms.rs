//! QMI DMS (0x02): Get Band Capabilities (0x0045) and Get Operating Mode (0x002D).

use std::time::Duration;

use crate::bands::{bands_to_mask_words, mask64_to_bands};
use crate::qmi::{Client, Error, Message};

pub const GET_OPERATING_MODE: u16 = 0x002d;
pub const GET_BAND_CAPABILITIES: u16 = 0x0045;

const TIMEOUT: Duration = Duration::from_secs(5);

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
}
