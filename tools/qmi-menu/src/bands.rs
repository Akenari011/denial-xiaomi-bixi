//! Band masks, RAT mode presets, and exact libqmi `QmiNasActiveBand` tables.

/// QMI NAS RAT mode preference bitmask (TLV 0x11, u16).
pub mod rat_mode {
    pub const CDMA_1X: u16 = 1 << 0;
    pub const CDMA_EVDO: u16 = 1 << 1;
    pub const GSM: u16 = 1 << 2;
    pub const UMTS: u16 = 1 << 3;
    pub const LTE: u16 = 1 << 4;
    pub const TD_SCDMA: u16 = 1 << 5;
    pub const NR5G: u16 = 1 << 6;

    pub const AUTO_ALL: u16 = GSM | UMTS | LTE | NR5G;
    pub const NR5G_ONLY: u16 = NR5G;
    pub const NR5G_LTE: u16 = LTE | NR5G;
    pub const LTE_ONLY: u16 = LTE;

    pub fn describe(mask: u16) -> String {
        let mut parts = Vec::new();
        if mask & NR5G != 0 { parts.push("5GNR"); }
        if mask & LTE != 0 { parts.push("LTE"); }
        if mask & UMTS != 0 { parts.push("UMTS"); }
        if mask & GSM != 0 { parts.push("GSM"); }
        if mask & TD_SCDMA != 0 { parts.push("TDSCDMA"); }
        if mask & CDMA_1X != 0 { parts.push("CDMA1X"); }
        if mask & CDMA_EVDO != 0 { parts.push("EVDO"); }
        if parts.is_empty() {
            "None".to_owned()
        } else {
            parts.join(" + ")
        }
    }
}

/// High-level RAT preset for CLI and GUI.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RatPreset {
    Auto,
    NrOnly,
    NrLte,
    LteOnly,
}

impl RatPreset {
    pub fn mode_mask(self) -> u16 {
        match self {
            RatPreset::Auto => rat_mode::AUTO_ALL,
            RatPreset::NrOnly => rat_mode::NR5G_ONLY,
            RatPreset::NrLte => rat_mode::NR5G_LTE,
            RatPreset::LteOnly => rat_mode::LTE_ONLY,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            RatPreset::Auto => "Auto (5G/4G/3G/2G)",
            RatPreset::NrOnly => "NR5G Only",
            RatPreset::NrLte => "NR5G + LTE",
            RatPreset::LteOnly => "LTE Only",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "auto" | "all" => Some(RatPreset::Auto),
            "nr" | "nr-only" | "nr5g" | "nr5g-only" | "5g" | "5g-only" => Some(RatPreset::NrOnly),
            "nr-lte" | "nr+lte" | "nr5g-lte" | "5g-4g" | "5g+4g" => Some(RatPreset::NrLte),
            "lte" | "lte-only" | "4g" | "4g-only" => Some(RatPreset::LteOnly),
            _ => None,
        }
    }

    pub fn from_mask(mask: u16) -> Option<Self> {
        let norm = mask & (rat_mode::GSM | rat_mode::UMTS | rat_mode::LTE | rat_mode::NR5G);
        match norm {
            rat_mode::AUTO_ALL => Some(RatPreset::Auto),
            rat_mode::NR5G_ONLY => Some(RatPreset::NrOnly),
            rat_mode::NR5G_LTE => Some(RatPreset::NrLte),
            rat_mode::LTE_ONLY => Some(RatPreset::LteOnly),
            _ => None,
        }
    }
}

/// NR5G operating mode controlled via SA/NSA band masks in SSP.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NrMode {
    SaAndNsa,
    SaOnly,
    NsaOnly,
}

impl NrMode {
    pub fn label(self) -> &'static str {
        match self {
            NrMode::SaAndNsa => "SA + NSA",
            NrMode::SaOnly => "SA Only",
            NrMode::NsaOnly => "NSA Only",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "sa+nsa" | "sa-nsa" | "both" | "auto" => Some(NrMode::SaAndNsa),
            "sa" | "sa-only" => Some(NrMode::SaOnly),
            "nsa" | "nsa-only" => Some(NrMode::NsaOnly),
            _ => None,
        }
    }

    /// Detect NR operating mode from SA and NSA band masks.
    pub fn detect(sa: &[u64; 8], nsa: &[u64; 8]) -> &'static str {
        let has_sa = !is_all_zero(sa);
        let has_nsa = !is_all_zero(nsa);
        match (has_sa, has_nsa) {
            (true, true) => "SA + NSA",
            (true, false) => "SA Only",
            (false, true) => "NSA Only",
            (false, false) => "NR Disabled (empty masks)",
        }
    }
}

/// Common LTE bands fallback when DMS caps are unavailable.
pub const COMMON_LTE_BANDS: &[u16] = &[
    1, 2, 3, 4, 5, 7, 8, 12, 13, 14, 17, 18, 19, 20, 25, 26, 28, 30, 32, 34, 38, 39, 40, 41, 42,
    43, 46, 48, 66, 71,
];

/// Common NR5G bands fallback when DMS caps are unavailable.
pub const COMMON_NR_BANDS: &[u16] = &[
    1, 2, 3, 5, 7, 8, 12, 14, 18, 20, 25, 26, 28, 30, 38, 40, 41, 48, 66, 71, 75, 77, 78, 79,
];

/// True if every word in a multi-word bitmask is zero.
pub fn is_all_zero(words: &[u64]) -> bool {
    words.iter().all(|&w| w == 0)
}

/// Convert a 64-bit LTE band mask (bit `b - 1` = Band `b`) to sorted band numbers (1..=64).
pub fn mask64_to_bands(mask: u64) -> Vec<u16> {
    let mut out = Vec::new();
    for bit in 0..64u16 {
        if (mask >> bit) & 1 != 0 {
            out.push(bit + 1);
        }
    }
    out
}

/// Convert band numbers (1..=64) to a 64-bit LTE band mask. Out-of-range values are ignored.
pub fn bands_to_mask64(bands: &[u16]) -> u64 {
    let mut mask = 0u64;
    for &b in bands {
        if (1..=64).contains(&b) {
            mask |= 1u64 << (b - 1);
        }
    }
    mask
}

/// Convert a multi-word band mask (`N * 64` bits; bit `b - 1` = Band `b`) to sorted band numbers.
pub fn mask_words_to_bands<const N: usize>(words: &[u64; N]) -> Vec<u16> {
    let mut out = Vec::new();
    for (wi, &word) in words.iter().enumerate() {
        if word == 0 {
            continue;
        }
        for bit in 0..64usize {
            if (word >> bit) & 1 != 0 {
                out.push((wi * 64 + bit + 1) as u16);
            }
        }
    }
    out
}

/// Convert band numbers (`1..=N*64`) to a multi-word bitmask. Out-of-range values are ignored.
pub fn bands_to_mask_words<const N: usize>(bands: &[u16]) -> [u64; N] {
    let mut words = [0u64; N];
    let max_band = (N * 64) as u16;
    for &b in bands {
        if b >= 1 && b <= max_band {
            let idx = (b - 1) as usize;
            words[idx / 64] |= 1u64 << (idx % 64);
        }
    }
    words
}

/// Check if band `b` is enabled in a multi-word bitmask.
pub fn mask_has_band<const N: usize>(words: &[u64; N], b: u16) -> bool {
    if b == 0 || b > (N * 64) as u16 {
        return false;
    }
    let idx = (b - 1) as usize;
    (words[idx / 64] >> (idx % 64)) & 1 != 0
}

/// Set or clear band `b` in a multi-word bitmask.
pub fn mask_set_band<const N: usize>(words: &mut [u64; N], b: u16, enabled: bool) {
    if b == 0 || b > (N * 64) as u16 {
        return;
    }
    let idx = (b - 1) as usize;
    if enabled {
        words[idx / 64] |= 1u64 << (idx % 64);
    } else {
        words[idx / 64] &= !(1u64 << (idx % 64));
    }
}

/// Encode `[u64; N]` to little-endian byte vector.
pub fn encode_mask_le<const N: usize>(words: &[u64; N]) -> Vec<u8> {
    let mut out = Vec::with_capacity(N * 8);
    for w in words {
        out.extend_from_slice(&w.to_le_bytes());
    }
    out
}

/// Decode little-endian bytes into `[u64; N]`. Returns `None` if length is not `N * 8`.
pub fn decode_mask_le<const N: usize>(bytes: &[u8]) -> Option<[u64; N]> {
    if bytes.len() != N * 8 {
        return None;
    }
    let mut out = [0u64; N];
    for (i, slot) in out.iter_mut().enumerate() {
        let off = i * 8;
        *slot = u64::from_le_bytes(bytes[off..off + 8].try_into().ok()?);
    }
    Some(out)
}

/// Format a sorted band list compactly, e.g. `"B1, B3, B7, B41"` or `"n1, n28, n78"`.
pub fn format_band_list(prefix: &str, bands: &[u16]) -> String {
    if bands.is_empty() {
        return "none".to_owned();
    }
    bands
        .iter()
        .map(|b| format!("{prefix}{b}"))
        .collect::<Vec<_>>()
        .join(", ")
}

/// Decode exact libqmi `QmiNasActiveBand` value to a readable ASCII label.
pub fn active_band_name(band: u16) -> String {
    let name: Option<&str> = match band {
        // GSM
        40 => Some("GSM 450"),
        41 => Some("GSM 480"),
        42 => Some("GSM 750"),
        43 => Some("GSM 850"),
        44 => Some("GSM 900E"),
        45 => Some("GSM 900P"),
        46 => Some("GSM 900R"),
        47 => Some("GSM 1800"),
        48 => Some("GSM 1900"),
        // WCDMA
        80 => Some("WCDMA B1 (2100)"),
        81 => Some("WCDMA B2 (1900)"),
        82 => Some("WCDMA B3 (1800)"),
        83 => Some("WCDMA B4 (1700)"),
        84 => Some("WCDMA B5 (850)"),
        85 => Some("WCDMA B6 (800)"),
        86 => Some("WCDMA B7 (2600)"),
        87 => Some("WCDMA B8 (900)"),
        88 => Some("WCDMA B9 (1700)"),
        90 => Some("WCDMA B11 (1500)"),
        91 => Some("WCDMA B19 (850)"),
        // E-UTRAN (LTE) - exact libqmi enum values
        120 => Some("LTE B1"),
        121 => Some("LTE B2"),
        122 => Some("LTE B3"),
        123 => Some("LTE B4"),
        124 => Some("LTE B5"),
        125 => Some("LTE B6"),
        126 => Some("LTE B7"),
        127 => Some("LTE B8"),
        128 => Some("LTE B9"),
        129 => Some("LTE B10"),
        130 => Some("LTE B11"),
        131 => Some("LTE B12"),
        132 => Some("LTE B13"),
        133 => Some("LTE B14"),
        134 => Some("LTE B17"),
        135 => Some("LTE B33"),
        136 => Some("LTE B34"),
        137 => Some("LTE B35"),
        138 => Some("LTE B36"),
        139 => Some("LTE B37"),
        140 => Some("LTE B38"),
        141 => Some("LTE B39"),
        142 => Some("LTE B40"),
        143 => Some("LTE B18"),
        144 => Some("LTE B19"),
        145 => Some("LTE B20"),
        146 => Some("LTE B21"),
        147 => Some("LTE B24"),
        148 => Some("LTE B25"),
        149 => Some("LTE B41"),
        150 => Some("LTE B42"),
        151 => Some("LTE B43"),
        152 => Some("LTE B23"),
        153 => Some("LTE B26"),
        154 => Some("LTE B32"),
        155 => Some("LTE B125"),
        156 => Some("LTE B126"),
        157 => Some("LTE B127"),
        158 => Some("LTE B28"),
        159 => Some("LTE B29"),
        160 => Some("LTE B30"),
        161 => Some("LTE B66"),
        162 => Some("LTE B250"),
        163 => Some("LTE B46"),
        164 => Some("LTE B27"),
        165 => Some("LTE B31"),
        166 => Some("LTE B47"),
        167 => Some("LTE B48"),
        168 => Some("LTE B71"),
        // TD-SCDMA
        200 => Some("TDSCDMA A"),
        201 => Some("TDSCDMA B"),
        202 => Some("TDSCDMA C"),
        203 => Some("TDSCDMA D"),
        204 => Some("TDSCDMA E"),
        205 => Some("TDSCDMA F"),
        // NR5G - exact libqmi enum values
        250 => Some("NR n1"),
        251 => Some("NR n2"),
        252 => Some("NR n3"),
        253 => Some("NR n5"),
        254 => Some("NR n7"),
        255 => Some("NR n8"),
        256 => Some("NR n20"),
        257 => Some("NR n28"),
        258 => Some("NR n38"),
        259 => Some("NR n41"),
        260 => Some("NR n50"),
        261 => Some("NR n51"),
        262 => Some("NR n66"),
        263 => Some("NR n70"),
        264 => Some("NR n71"),
        265 => Some("NR n74"),
        266 => Some("NR n75"),
        267 => Some("NR n76"),
        268 => Some("NR n77"),
        269 => Some("NR n78"),
        270 => Some("NR n79"),
        271 => Some("NR n80"),
        272 => Some("NR n81"),
        273 => Some("NR n82"),
        274 => Some("NR n83"),
        275 => Some("NR n84"),
        276 => Some("NR n85"),
        277 => Some("NR n257"),
        278 => Some("NR n258"),
        279 => Some("NR n259"),
        280 => Some("NR n260"),
        281 => Some("NR n261"),
        282 => Some("NR n12"),
        283 => Some("NR n25"),
        284 => Some("NR n34"),
        285 => Some("NR n39"),
        286 => Some("NR n40"),
        287 => Some("NR n65"),
        288 => Some("NR n86"),
        289 => Some("NR n48"),
        290 => Some("NR n14"),
        291 => Some("NR n13"),
        292 => Some("NR n18"),
        293 => Some("NR n26"),
        294 => Some("NR n30"),
        295 => Some("NR n29"),
        296 => Some("NR n53"),
        297 => Some("NR n46"),
        298 => Some("NR n91"),
        299 => Some("NR n92"),
        300 => Some("NR n93"),
        301 => Some("NR n94"),
        315 => Some("NR n100"),
        316 => Some("NR n101"),
        _ => None,
    };
    match name {
        Some(s) => s.to_owned(),
        None => format!("Band({band})"),
    }
}

/// Decode exact libqmi `QmiNasDLBandwidth` enum value.
pub fn dl_bandwidth_name(bw: u32) -> &'static str {
    match bw {
        0 => "1.4 MHz",
        1 => "3 MHz",
        2 => "5 MHz",
        3 => "10 MHz",
        4 => "15 MHz",
        5 => "20 MHz",
        6 => "NR 5 MHz",
        7 => "NR 10 MHz",
        8 => "NR 15 MHz",
        9 => "NR 20 MHz",
        10 => "NR 25 MHz",
        11 => "NR 30 MHz",
        12 => "NR 40 MHz",
        13 => "NR 50 MHz",
        14 => "NR 60 MHz",
        15 => "NR 80 MHz",
        16 => "NR 90 MHz",
        17 => "NR 100 MHz",
        18 => "NR 200 MHz",
        19 => "NR 400 MHz",
        20 => "GSM 0.2 MHz",
        21 => "TDSCDMA 1.6 MHz",
        22 => "WCDMA 5 MHz",
        23 => "WCDMA 10 MHz",
        24 => "NR 70 MHz",
        _ => "Unknown",
    }
}

/// Numeric downlink bandwidth in MHz for exact libqmi `QmiNasDLBandwidth` values.
pub fn dl_bandwidth_mhz(bw: u32) -> Option<f32> {
    match bw {
        0 => Some(1.4),
        1 => Some(3.0),
        2 => Some(5.0),
        3 => Some(10.0),
        4 => Some(15.0),
        5 => Some(20.0),
        6 => Some(5.0),
        7 => Some(10.0),
        8 => Some(15.0),
        9 => Some(20.0),
        10 => Some(25.0),
        11 => Some(30.0),
        12 => Some(40.0),
        13 => Some(50.0),
        14 => Some(60.0),
        15 => Some(80.0),
        16 => Some(90.0),
        17 => Some(100.0),
        18 => Some(200.0),
        19 => Some(400.0),
        20 => Some(0.2),
        21 => Some(1.6),
        22 => Some(5.0),
        23 => Some(10.0),
        24 => Some(70.0),
        _ => None,
    }
}

/// Format bandwidth in MHz without trailing `.0` for integer values.
pub fn format_mhz(mhz: f32) -> String {
    if (mhz - mhz.round()).abs() < 0.05 {
        format!("{} MHz", mhz.round() as u32)
    } else {
        format!("{mhz:.1} MHz")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mask64_round_trip_and_bounds() {
        let bands = vec![1, 3, 7, 28, 41, 64];
        let mask = bands_to_mask64(&[1, 3, 7, 28, 41, 64, 0, 65, 255]);
        assert_eq!(mask, (1 << 0) | (1 << 2) | (1 << 6) | (1 << 27) | (1 << 40) | (1 << 63));
        assert_eq!(mask64_to_bands(mask), bands);
    }

    #[test]
    fn ext_lte_and_nr_masks_round_trip() {
        let lte = bands_to_mask_words::<4>(&[1, 3, 41, 64, 65, 66, 71, 256, 257]);
        assert_eq!(mask_words_to_bands(&lte), vec![1, 3, 41, 64, 65, 66, 71, 256]);
        let bytes = encode_mask_le(&lte);
        assert_eq!(bytes.len(), 32);
        assert_eq!(decode_mask_le::<4>(&bytes), Some(lte));
        assert_eq!(decode_mask_le::<4>(&bytes[..31]), None);

        let mut nr = bands_to_mask_words::<8>(&[1, 28, 41, 77, 78, 79, 257, 260, 512]);
        assert!(mask_has_band(&nr, 78));
        assert!(mask_has_band(&nr, 257));
        assert!(mask_has_band(&nr, 512));
        assert!(!mask_has_band(&nr, 0));
        assert!(!mask_has_band(&nr, 513));
        mask_set_band(&mut nr, 78, false);
        assert!(!mask_has_band(&nr, 78));
        mask_set_band(&mut nr, 79, true);
        assert!(mask_has_band(&nr, 79));
        let nr_bytes = encode_mask_le(&nr);
        assert_eq!(nr_bytes.len(), 64);
        assert_eq!(decode_mask_le::<8>(&nr_bytes), Some(nr));
    }

    #[test]
    fn active_band_names_match_libqmi_enums() {
        assert_eq!(active_band_name(120), "LTE B1");
        assert_eq!(active_band_name(143), "LTE B18");
        assert_eq!(active_band_name(149), "LTE B41");
        assert_eq!(active_band_name(158), "LTE B28");
        assert_eq!(active_band_name(161), "LTE B66");
        assert_eq!(active_band_name(168), "LTE B71");
        assert_eq!(active_band_name(257), "NR n28");
        assert_eq!(active_band_name(259), "NR n41");
        assert_eq!(active_band_name(269), "NR n78");
        assert_eq!(active_band_name(270), "NR n79");
        assert_eq!(active_band_name(277), "NR n257");
        assert_eq!(active_band_name(282), "NR n12");
        assert_eq!(active_band_name(285), "NR n39");
        assert_eq!(active_band_name(286), "NR n40");
        assert_eq!(active_band_name(289), "NR n48");
        assert_eq!(active_band_name(999), "Band(999)");
    }

    #[test]
    fn rat_and_nr_presets() {
        assert_eq!(RatPreset::parse("auto"), Some(RatPreset::Auto));
        assert_eq!(RatPreset::parse("nr-only"), Some(RatPreset::NrOnly));
        assert_eq!(RatPreset::parse("nr+lte"), Some(RatPreset::NrLte));
        assert_eq!(RatPreset::parse("lte-only"), Some(RatPreset::LteOnly));
        assert_eq!(RatPreset::NrLte.mode_mask(), rat_mode::LTE | rat_mode::NR5G);
        assert_eq!(RatPreset::from_mask(rat_mode::AUTO_ALL), Some(RatPreset::Auto));
        assert_eq!(rat_mode::describe(rat_mode::NR5G_LTE), "5GNR + LTE");
        assert_eq!(NrMode::parse("sa+nsa"), Some(NrMode::SaAndNsa));
        assert_eq!(NrMode::detect(&[1, 0, 0, 0, 0, 0, 0, 0], &[0; 8]), "SA Only");
        assert_eq!(NrMode::detect(&[0; 8], &[1, 0, 0, 0, 0, 0, 0, 0]), "NSA Only");
        assert_eq!(dl_bandwidth_name(17), "NR 100 MHz");
        assert_eq!(dl_bandwidth_mhz(17), Some(100.0));
        assert_eq!(dl_bandwidth_mhz(0), Some(1.4));
        assert_eq!(dl_bandwidth_mhz(0xff), None);
        assert_eq!(format_mhz(120.0), "120 MHz");
        assert_eq!(format_mhz(1.4), "1.4 MHz");
    }
}
