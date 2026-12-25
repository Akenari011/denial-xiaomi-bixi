//! Pure-Rust read-only Qualcomm QRTR DIAG (service 4097) listener & decoders.
//!
//! Strictly read-only and manual-opt-in: never touches `/dev/rpmsg*`, never calls
//! `RPMSG_CREATE_EPT_IOCTL`, never writes NV/MBN/EFS. On SM8750, publishes QRTR
//! service `4097` (`CNTL=0`, `DATA=2`, `DCI=4`) and looks up `CMD=1` per `linux-msm/diag`
//! `router/peripheral-qrtr.c`. Waits for modem-initiated `FEATURE_MASK (8)` and
//! `DIAG_ID (33)` handshake before sending read-only log masks.

use std::collections::BTreeMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::qrtr::{self, Addr, Socket};
use crate::wds::format_bps;

// QRTR DIAG service constants (verified from linux-msm/diag router/peripheral-qrtr.c).
pub const DIAG_QRTR_SERVICE_ID: u32 = 4097; // 0x1001
pub const DIAG_QRTR_MODEM_BASE: u16 = 0;
pub const DIAG_QRTR_INST_CNTL: u16 = 0;
pub const DIAG_QRTR_INST_CMD: u16 = 1;
pub const DIAG_QRTR_INST_DATA: u16 = 2;
pub const DIAG_QRTR_INST_DCI: u16 = 4;

pub const DIAG_DISABLED_REASON: &str = "DIAG off (manual QRTR 4097 toggle)";

// DIAG framing & packet IDs (verified from linux-msm/diag & fgsect/scat).
pub const DIAG_LOG_F: u8 = 0x10;
/// Enhanced / secure log packet (`DIAG_LOG_ENHD_F`, named `DIAG_SECURE_LOG_F` in scat).
///
/// Verified from `fgsect/scat` `src/scat/parsers/qualcomm/diagcmd.py`
/// (`DIAG_SECURE_LOG_F = 0x9e`) and `qualcommparser.py` `parse_diag_secure_log`
/// (commit `1c620fcce61e`, struct format `<B B H H H B B H L L H H`, 24-byte header):
/// - `[0]`: cmd_code = 0x9E
/// - `[1..12]`: version/flags, subsystem/radio/diag fields (`unk1..unk7`)
/// - `[12..16]`: sequence number (`seqnr`, u32 LE)
/// - `[16..20]`: reserved/flags (`unk8`, u32 LE)
/// - `[20..22]`: `item_len` (u16 LE) = `body.len() + 4` (counts `item_len(2) + log_id(2)`)
/// - `[22..24]`: `log_id` (u16 LE)
/// - `[24..]`: payload body (encrypted for secure-log items; never decrypted here)
pub const DIAG_LOG_ENHD_F: u8 = 0x9e;
/// Multi-SIM/multi-radio wrapper header (`<BBHL`: cmd, reserved1, reserved2, radio_id).
/// Verified from `fgsect/scat` `qualcommparser.py:971-986`.
pub const DIAG_MULTI_RADIO_CMD_F: u8 = 0x98;
pub const DIAG_LOG_CONFIG_F: u32 = 0x73;
pub const LOG_CONFIG_SET_MASK_OP: u32 = 3;
const NHDLC_FLAG: u8 = 0x7e;
const NHDLC_VERSION: u8 = 0x01;
const HDLC_ESC: u8 = 0x7d;
const HDLC_ESC_XOR: u8 = 0x20;

// DIAG_CNTL message IDs (verified from linux-msm/diag router/diag_cntl.c).
const DIAG_CNTL_CMD_REGISTER: u32 = 1;
const DIAG_CNTL_CMD_DIAG_MODE: u32 = 3;
const DIAG_CNTL_CMD_FEATURE_MASK: u32 = 8;
const DIAG_CNTL_CMD_LOG_MASK: u32 = 9;
const DIAG_CNTL_CMD_NUM_PRESETS: u32 = 12;
const DIAG_CNTL_CMD_BUFFERING_TX_MODE: u32 = 17;
const DIAG_CNTL_CMD_DEREGISTER: u32 = 27;
const DIAG_CNTL_CMD_DIAG_ID: u32 = 33;
const DIAG_CTRL_MASK_VALID: u8 = 3;

// DIAG feature bits (verified from linux-msm/diag router/diag.h).
pub const DIAG_FEATURE_FEATURE_MASK_SUPPORT: u32 = 1 << 0;
pub const DIAG_FEATURE_DIAG_MASTER_SETS_COMMON_MASK: u32 = 1 << 1;
pub const DIAG_FEATURE_REQ_RSP_SUPPORT: u32 = 1 << 4;
pub const DIAG_FEATURE_APPS_HDLC_ENCODE: u32 = 1 << 6;
pub const DIAG_FEATURE_SOCKETS_ENABLED: u32 = 1 << 13;
pub const DIAG_FEATURE_DIAG_ID: u32 = 1 << 15;
pub const DIAG_FEATURE_DIAG_ID_FEATURE_MASK: u32 = 1 << 19;

// Equipment 0x0B log IDs (verified from fgsect/scat).
pub const LOG_EQUIP_ID_NAS: u8 = 0x0b;
pub const LOG_LTE_NAS_ESM_PLAIN_IN: u16 = 0xb0e2;
pub const LOG_LTE_NAS_ESM_PLAIN_OUT: u16 = 0xb0e3;
pub const LOG_NR_NAS_5GSM_PLAIN_IN: u16 = 0xb800;
pub const LOG_NR_NAS_5GSM_PLAIN_OUT: u16 = 0xb801;
pub const LOG_NR_NAS_5GMM_PLAIN_IN: u16 = 0xb80a;
pub const LOG_NR_NAS_5GMM_PLAIN_OUT: u16 = 0xb80b;
pub const LOG_NR_NAS_5GMM_CONTAINER: u16 = 0xb814;
pub const LOG_NR_ML1_MEAS_DB_UPDATE: u16 = 0xb97f;
pub const NAS_LOG_LAST_ITEM: u32 = 0x0980;

const ENABLED_NAS_ITEMS: &[u16] = &[
    LOG_LTE_NAS_ESM_PLAIN_IN,
    LOG_LTE_NAS_ESM_PLAIN_OUT,
    LOG_NR_NAS_5GSM_PLAIN_IN,
    LOG_NR_NAS_5GSM_PLAIN_OUT,
    LOG_NR_NAS_5GMM_PLAIN_IN,
    LOG_NR_NAS_5GMM_PLAIN_OUT,
    LOG_NR_NAS_5GMM_CONTAINER,
    LOG_NR_ML1_MEAS_DB_UPDATE,
];

// 3GPP TS 24.501 & TS 24.301 constants.
const EPD_5GSM: u8 = 0x2e;
const EPD_5GMM: u8 = 0x7e;
const MSG_5GMM_DL_NAS_TRANSPORT: u8 = 0x68;
const MSG_5GSM_PDU_SESSION_EST_ACCEPT: u8 = 0xc2;
const MSG_5GSM_PDU_SESSION_MOD_COMMAND: u8 = 0xc9;
const PD_EPS_SESSION_MGMT: u8 = 0x02;
const MSG_ESM_ACT_DEFAULT_BEARER_REQ: u8 = 0xc1;

/// Parsed 5G NR serving or neighbor cell from `0xB97F` (`LOG_5GNR_ML1_MEAS_DATABASE_UPDATE`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NrNeighborCell {
    pub arfcn: u32,
    pub pci: u16,
    pub is_serving: bool,
    /// RSRP in centi-dBm (e.g. `-9525` => `-95.25 dBm`).
    pub rsrp_centi_dbm: Option<i32>,
    /// RSRQ in centi-dB (e.g. `-1050` => `-10.50 dB`).
    pub rsrq_centi_db: Option<i32>,
    pub num_beams: u8,
}

impl NrNeighborCell {
    pub fn rsrp_dbm(&self) -> Option<f32> {
        self.rsrp_centi_dbm.map(|v| v as f32 / 100.0)
    }

    pub fn rsrq_db(&self) -> Option<f32> {
        self.rsrq_centi_db.map(|v| v as f32 / 100.0)
    }
}

/// Parsed carrier-provisioned AMBR / QoS snapshot captured from DIAG OTA signaling.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiagCapture {
    pub source: String,
    pub log_id: u16,
    pub timestamp_unix: u64,
    pub is_5g: bool,
    pub pdu_session_id: Option<u8>,
    pub apn_or_dnn: Option<String>,
    pub dl_ambr_bps: Option<u64>,
    pub ul_ambr_bps: Option<u64>,
    pub five_qi: Option<u8>,
    pub qfi: Option<u8>,
    pub qci: Option<u8>,
    pub summary: String,
}

impl DiagCapture {
    pub fn format_ambr(&self) -> Option<String> {
        match (self.dl_ambr_bps, self.ul_ambr_bps) {
            (Some(dl), Some(ul)) => Some(format!("DL {} / UL {}", format_bps(dl), format_bps(ul))),
            (Some(dl), None) => Some(format!("DL {}", format_bps(dl))),
            (None, Some(ul)) => Some(format!("UL {}", format_bps(ul))),
            (None, None) => None,
        }
    }

    pub fn format_qos_id(&self) -> Option<String> {
        if let Some(fqi) = self.five_qi {
            if let Some(qfi) = self.qfi {
                return Some(format!("5QI {fqi} (QFI {qfi})"));
            }
            return Some(format!("5QI {fqi}"));
        }
        if let Some(qci) = self.qci {
            return Some(format!("QCI {qci}"));
        }
        self.qfi.map(|qfi| format!("QFI {qfi} (5QI N/A)"))
    }
}

/// Live status of the read-only QRTR 4097 DIAG listener.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DiagState {
    pub enabled: bool,
    pub connected: bool,
    pub handshake_done: bool,
    pub permission_denied: bool,
    pub transport: Option<String>,
    pub status: String,
    pub packets_seen: u64,
    pub last_capture: Option<DiagCapture>,
    pub nr_neighbors: Vec<NrNeighborCell>,
    pub nr_meas_note: Option<String>,
    /// Counts of outer and unwrapped DIAG command bytes (e.g. `0x98`, `0x10`).
    pub cmd_counts: BTreeMap<u8, u64>,
    /// Counts of 16-bit `DIAG_LOG_F (0x10)` `log_id`s seen.
    pub log_id_counts: BTreeMap<u16, u64>,
    /// Count of `0x9E` (`DIAG_LOG_ENHD_F`) packets skipped as encrypted/unparseable
    /// secure-log bodies (decryption is intentionally never attempted).
    pub enhd_enc_count: u64,
    /// Hex preview of the first `0x9E` packet (28B, prioritized over other samples
    /// until NR cells or 5G AMBR are decoded) or an unmatched log_id / frame (24B).
    pub sample_hex: Option<String>,
    /// First 32 bytes hex of a `0xB97F` payload that failed to decode or returned 0 cells.
    pub b97f_sample_hex: Option<String>,
}

impl DiagState {
    pub fn format_cmd_counts(&self) -> String {
        let mut items: Vec<(u8, u64)> = self.cmd_counts.iter().map(|(&k, &v)| (k, v)).collect();
        items.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        let mut out: Vec<String> = items
            .into_iter()
            .take(8)
            .map(|(k, v)| format!("{k:#04x}:{v}"))
            .collect();
        if self.enhd_enc_count > 0 {
            out.push(format!("0x9e_enc:{}", self.enhd_enc_count));
        }
        out.join(", ")
    }

    pub fn format_log_id_counts(&self) -> String {
        let mut items: Vec<(u16, u64)> = self.log_id_counts.iter().map(|(&k, &v)| (k, v)).collect();
        items.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        items
            .into_iter()
            .take(8)
            .map(|(k, v)| format!("{k:#06x}:{v}"))
            .collect::<Vec<_>>()
            .join(", ")
    }
}

/// Background non-blocking QRTR 4097 DIAG listener handle.
pub struct DiagMonitor {
    enabled: bool,
    stop: Arc<AtomicBool>,
    state: Arc<Mutex<DiagState>>,
    join: Option<JoinHandle<()>>,
}

impl DiagMonitor {
    /// Safe disabled handle: never opens QRTR DIAG sockets or publishes service 4097.
    pub fn disabled() -> Self {
        Self {
            enabled: false,
            stop: Arc::new(AtomicBool::new(true)),
            state: Arc::new(Mutex::new(DiagState {
                enabled: false,
                connected: false,
                handshake_done: false,
                permission_denied: false,
                transport: None,
                status: DIAG_DISABLED_REASON.to_owned(),
                packets_seen: 0,
                last_capture: None,
                nr_neighbors: Vec::new(),
                nr_meas_note: None,
                cmd_counts: BTreeMap::new(),
                log_id_counts: BTreeMap::new(),
                enhd_enc_count: 0,
                sample_hex: None,
                b97f_sample_hex: None,
            })),
            join: None,
        }
    }

    /// Default OFF on SM8750: user explicitly enables QRTR 4097 DIAG via UI toggle.
    pub fn start() -> Self {
        Self::disabled()
    }

    /// Start the pure-Rust read-only QRTR service `4097` listener on a background thread.
    pub fn start_qrtr() -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let state = Arc::new(Mutex::new(DiagState {
            enabled: true,
            connected: false,
            handshake_done: false,
            permission_denied: false,
            transport: Some("QRTR 4097".to_owned()),
            status: "Publishing QRTR 4097 (CNTL=0, DATA=2, DCI=4), waiting...".to_owned(),
            packets_seen: 0,
            last_capture: None,
            nr_neighbors: Vec::new(),
            nr_meas_note: None,
            cmd_counts: BTreeMap::new(),
            log_id_counts: BTreeMap::new(),
            enhd_enc_count: 0,
            sample_hex: None,
            b97f_sample_hex: None,
        }));
        let stop_bg = Arc::clone(&stop);
        let state_bg = Arc::clone(&state);
        let join = thread::Builder::new()
            .name("bixi-diag-qrtr".to_owned())
            .spawn(move || run_qrtr_diag_loop(stop_bg, state_bg))
            .ok();
        if join.is_none() {
            update_state(&state, |s| {
                s.enabled = false;
                s.status = "Failed to spawn DIAG QRTR thread".to_owned();
            });
            return Self {
                enabled: false,
                stop,
                state,
                join: None,
            };
        }
        Self {
            enabled: true,
            stop,
            state,
            join,
        }
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled
    }

    /// Stop the listener immediately and wait for QRTR unpublish to finish.
    pub fn stop(&mut self) {
        self.enabled = false;
        self.stop.store(true, Ordering::Relaxed);
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
        update_state(&self.state, |s| {
            s.enabled = false;
            s.connected = false;
            s.handshake_done = false;
            s.status = DIAG_DISABLED_REASON.to_owned();
        });
    }

    pub fn snapshot(&self) -> DiagState {
        self.state.lock().map(|g| g.clone()).unwrap_or_default()
    }
}

impl Drop for DiagMonitor {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(j) = self.join.take() {
            let _ = j.join();
        }
    }
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn update_state(state: &Arc<Mutex<DiagState>>, f: impl FnOnce(&mut DiagState)) {
    if let Ok(mut g) = state.lock() {
        f(&mut g);
    }
}

fn hex_preview(bytes: &[u8], max: usize) -> String {
    bytes
        .iter()
        .take(max)
        .map(|b| format!("{b:02x}"))
        .collect::<Vec<_>>()
        .join("")
}

// ---------------------------------------------------------------------------
// HDLC CRC-16-CCITT & non-HDLC framing (verified from linux-msm/diag)
// ---------------------------------------------------------------------------

fn hdlc_crc16(data: &[u8]) -> u16 {
    let mut crc: u16 = 0xffff;
    for &b in data {
        crc ^= u16::from(b);
        for _ in 0..8 {
            if (crc & 1) != 0 {
                crc = (crc >> 1) ^ 0x8408;
            } else {
                crc >>= 1;
            }
        }
    }
    !crc
}

pub fn hdlc_encode(payload: &[u8]) -> Vec<u8> {
    let crc = hdlc_crc16(payload).to_le_bytes();
    let mut out = Vec::with_capacity((payload.len() + 2) * 2 + 1);
    for &b in payload.iter().chain(crc.iter()) {
        if b == NHDLC_FLAG || b == HDLC_ESC {
            out.push(HDLC_ESC);
            out.push(b ^ HDLC_ESC_XOR);
        } else {
            out.push(b);
        }
    }
    out.push(NHDLC_FLAG);
    out
}

pub fn non_hdlc_encode(payload: &[u8]) -> Vec<u8> {
    let len = u16::try_from(payload.len()).unwrap_or(u16::MAX);
    let mut out = Vec::with_capacity(payload.len() + 5);
    out.push(NHDLC_FLAG);
    out.push(NHDLC_VERSION);
    out.extend_from_slice(&len.to_le_bytes());
    out.extend_from_slice(payload);
    out.push(NHDLC_FLAG);
    out
}

/// Decode a single `struct non_hdlc_pkt` (`0x7e, 0x01, len_le16, payload[len], 0x7e`).
pub fn decode_non_hdlc_frame(pkt: &[u8]) -> Option<&[u8]> {
    if pkt.len() < 5 || pkt[0] != NHDLC_FLAG || pkt[1] != NHDLC_VERSION {
        return None;
    }
    let len = u16::from_le_bytes([pkt[2], pkt[3]]) as usize;
    let end = 4usize.checked_add(len)?;
    if end >= pkt.len() || pkt[end] != NHDLC_FLAG {
        return None;
    }
    Some(&pkt[4..end])
}

/// Decode all concatenated `struct non_hdlc_pkt` frames in one QRTR DATA datagram.
/// Returns `(frames, consumed_bytes)`.
pub fn decode_non_hdlc_frames(buf: &[u8]) -> (Vec<&[u8]>, usize) {
    let mut frames = Vec::new();
    let mut off = 0usize;
    while off + 5 <= buf.len() {
        if buf[off] != NHDLC_FLAG || buf[off + 1] != NHDLC_VERSION {
            break;
        }
        let len = u16::from_le_bytes([buf[off + 2], buf[off + 3]]) as usize;
        let Some(end) = off.checked_add(4).and_then(|s| s.checked_add(len)) else {
            break;
        };
        if end >= buf.len() || buf[end] != NHDLC_FLAG {
            break;
        }
        frames.push(&buf[off + 4..end]);
        off = end + 1;
    }
    (frames, off)
}

/// Strip Qualcomm `0x98` (`DIAG_MULTI_RADIO_CMD_F`) 8-byte wrapper headers (`<BBHL`).
/// Caps iterations to avoid malformed loops.
pub fn unwrap_diag_packet(mut pkt: &[u8]) -> &[u8] {
    for _ in 0..4 {
        if pkt.len() >= 8 && pkt[0] == DIAG_MULTI_RADIO_CMD_F {
            pkt = &pkt[8..];
        } else {
            break;
        }
    }
    pkt
}

pub struct HdlcDecoder {
    buf: Vec<u8>,
    escape: bool,
}

impl Default for HdlcDecoder {
    fn default() -> Self {
        Self {
            buf: Vec::with_capacity(4096),
            escape: false,
        }
    }
}

impl HdlcDecoder {
    pub fn push(&mut self, chunk: &[u8]) -> Vec<Vec<u8>> {
        let mut frames = Vec::new();
        for &b in chunk {
            if b == NHDLC_FLAG {
                if self.buf.len() >= 3 {
                    let payload_len = self.buf.len() - 2;
                    let expected = hdlc_crc16(&self.buf[..payload_len]).to_le_bytes();
                    if self.buf[payload_len..] == expected {
                        frames.push(self.buf[..payload_len].to_vec());
                    }
                }
                self.buf.clear();
                self.escape = false;
            } else if b == HDLC_ESC {
                self.escape = true;
            } else {
                let val = if self.escape { b ^ HDLC_ESC_XOR } else { b };
                self.escape = false;
                if self.buf.len() < 16384 {
                    self.buf.push(val);
                } else {
                    self.buf.clear();
                }
            }
        }
        frames
    }
}

// ---------------------------------------------------------------------------
// Read-only DIAG_CNTL / LOG_CONFIG packet builders & parsers
// ---------------------------------------------------------------------------

pub fn build_nas_log_mask_bytes() -> Vec<u8> {
    let len = (NAS_LOG_LAST_ITEM / 8 + 1) as usize;
    let mut mask = vec![0u8; len];
    for &log_id in ENABLED_NAS_ITEMS {
        let item = (log_id & 0x0fff) as usize;
        if item <= NAS_LOG_LAST_ITEM as usize {
            mask[item / 8] |= 1u8 << (item % 8);
        }
    }
    mask
}

pub fn build_cntl_feature_mask_pkt(mask: u32) -> Vec<u8> {
    let mut out = Vec::with_capacity(18);
    out.extend_from_slice(&DIAG_CNTL_CMD_FEATURE_MASK.to_le_bytes());
    out.extend_from_slice(&10u32.to_le_bytes()); // sizeof(mask_len + mask) + 2 per diag_cntl.c
    out.extend_from_slice(&4u32.to_le_bytes());
    out.extend_from_slice(&mask.to_le_bytes());
    out.extend_from_slice(&[0u8, 0u8]);
    out
}

pub fn parse_cntl_feature_mask(pkt: &[u8]) -> Option<u32> {
    if pkt.len() < 12 {
        return None;
    }
    let cmd = u32::from_le_bytes(pkt[0..4].try_into().ok()?);
    if cmd != DIAG_CNTL_CMD_FEATURE_MASK {
        return None;
    }
    let mask_len = u32::from_le_bytes(pkt[8..12].try_into().ok()?) as usize;
    if mask_len == 0 || pkt.len() < 12usize.checked_add(mask_len)? {
        return None;
    }
    let mut le = [0u8; 4];
    let copy_len = mask_len.min(4);
    le[..copy_len].copy_from_slice(&pkt[12..12 + copy_len]);
    Some(u32::from_le_bytes(le))
}

/// Compute negotiated local feature mask per `linux-msm/diag router/diag_cntl.c:279-319`.
pub fn negotiate_feature_mask(modem_mask: u32, has_cmd_channel: bool) -> u32 {
    let mut local_mask = DIAG_FEATURE_FEATURE_MASK_SUPPORT
        | DIAG_FEATURE_DIAG_MASTER_SETS_COMMON_MASK
        | DIAG_FEATURE_APPS_HDLC_ENCODE
        | DIAG_FEATURE_SOCKETS_ENABLED
        | DIAG_FEATURE_DIAG_ID
        | DIAG_FEATURE_DIAG_ID_FEATURE_MASK;
    if has_cmd_channel {
        local_mask |= DIAG_FEATURE_REQ_RSP_SUPPORT;
    }
    modem_mask & local_mask
}

/// Parse a `DIAG_CNTL_CMD_DIAG_ID (33)` request (`v1`/`v2`/`v3`) from the modem.
/// Returns `(version, requested_diag_id, process_name)`.
pub fn parse_diag_id_req(pkt: &[u8], agreed_features: u32) -> Option<(u32, u32, String)> {
    if pkt.len() < 16 {
        return None;
    }
    let cmd = u32::from_le_bytes(pkt[0..4].try_into().ok()?);
    if cmd != DIAG_CNTL_CMD_DIAG_ID {
        return None;
    }
    let version = u32::from_le_bytes(pkt[8..12].try_into().ok()?);
    let req_diag_id = u32::from_le_bytes(pkt[12..16].try_into().ok()?);
    let name_off = if (agreed_features & DIAG_FEATURE_DIAG_ID_FEATURE_MASK) != 0 && version >= 2 {
        if pkt.len() < 20 {
            return None;
        }
        let feature_len = u32::from_le_bytes(pkt[16..20].try_into().ok()?) as usize;
        20usize.checked_add(feature_len)?
    } else {
        16
    };
    if name_off >= pkt.len() {
        return None;
    }
    let raw = &pkt[name_off..];
    let end = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
    let name = String::from_utf8_lossy(&raw[..end]).into_owned();
    if name.is_empty() {
        return None;
    }
    Some((version, req_diag_id, name))
}

/// Build a `DIAG_CNTL_CMD_DIAG_ID (33)` v1 response per `diag_cntl.c:678-687`.
pub fn build_cntl_diag_id_resp(diag_id: u32, process_name: &str) -> Vec<u8> {
    let name = process_name.trim_end_matches('\0').as_bytes();
    let name_len = name.len() + 1;
    let hdr_len = (4 + 4 + name_len) as u32;
    let mut out = Vec::with_capacity(8 + hdr_len as usize);
    out.extend_from_slice(&DIAG_CNTL_CMD_DIAG_ID.to_le_bytes());
    out.extend_from_slice(&hdr_len.to_le_bytes());
    out.extend_from_slice(&1u32.to_le_bytes()); // DIAG_ID_VERSION_1
    out.extend_from_slice(&diag_id.to_le_bytes());
    out.extend_from_slice(name);
    out.push(0);
    out
}

pub fn build_cntl_log_mask_pkt() -> Vec<u8> {
    let mask = build_nas_log_mask_bytes();
    let hdr_len = (11 + mask.len()) as u32;
    let mut out = Vec::with_capacity(8 + hdr_len as usize);
    out.extend_from_slice(&DIAG_CNTL_CMD_LOG_MASK.to_le_bytes());
    out.extend_from_slice(&hdr_len.to_le_bytes());
    out.push(1); // stream_id
    out.push(DIAG_CTRL_MASK_VALID);
    out.push(LOG_EQUIP_ID_NAS);
    out.extend_from_slice(&NAS_LOG_LAST_ITEM.to_le_bytes());
    out.extend_from_slice(&(mask.len() as u32).to_le_bytes());
    out.extend_from_slice(&mask);
    out
}

pub fn build_cntl_diag_mode_pkt(diag_id: u8) -> Vec<u8> {
    let is_v2 = diag_id != 0;
    let mut out = Vec::with_capacity(45);
    out.extend_from_slice(&DIAG_CNTL_CMD_DIAG_MODE.to_le_bytes());
    out.extend_from_slice(&(if is_v2 { 37u32 } else { 36u32 }).to_le_bytes());
    out.extend_from_slice(&(if is_v2 { 2u32 } else { 1u32 }).to_le_bytes()); // version
    out.extend_from_slice(&1u32.to_le_bytes()); // sleep_vote
    out.extend_from_slice(&1u32.to_le_bytes()); // real_time
    for _ in 0..6 {
        out.extend_from_slice(&0u32.to_le_bytes());
    }
    if is_v2 {
        out.push(diag_id);
    }
    out
}

pub fn build_cntl_buffering_streaming_pkt(diag_id: u8) -> Vec<u8> {
    let is_v2 = diag_id != 0;
    let mut out = Vec::with_capacity(16);
    out.extend_from_slice(&DIAG_CNTL_CMD_BUFFERING_TX_MODE.to_le_bytes());
    out.extend_from_slice(&(if is_v2 { 7u32 } else { 6u32 }).to_le_bytes());
    out.extend_from_slice(&(if is_v2 { 2u32 } else { 1u32 }).to_le_bytes());
    if is_v2 {
        out.push(diag_id);
    }
    out.push(0); // stream_id
    out.push(0); // streaming mode
    out
}

/// Read-only `DIAG_LOG_CONFIG_F (0x73)` `SET_MASK_OP (3)` for equipment `0x0B`.
pub fn build_log_config_set_mask_cmd() -> Vec<u8> {
    let mask = build_nas_log_mask_bytes();
    let mut out = Vec::with_capacity(16 + mask.len());
    out.extend_from_slice(&DIAG_LOG_CONFIG_F.to_le_bytes());
    out.extend_from_slice(&LOG_CONFIG_SET_MASK_OP.to_le_bytes());
    out.extend_from_slice(&u32::from(LOG_EQUIP_ID_NAS).to_le_bytes());
    out.extend_from_slice(&NAS_LOG_LAST_ITEM.to_le_bytes());
    out.extend_from_slice(&mask);
    out
}

/// Split a QRTR CNTL datagram into individual `[cmd, len, body...]` sub-packets.
pub fn split_cntl_packets(buf: &[u8]) -> Vec<&[u8]> {
    let mut out = Vec::new();
    let mut off = 0usize;
    while off + 8 <= buf.len() {
        let len = u32::from_le_bytes(buf[off + 4..off + 8].try_into().unwrap()) as usize;
        let Some(end) = off.checked_add(8).and_then(|s| s.checked_add(len)) else {
            break;
        };
        if end > buf.len() {
            break;
        }
        out.push(&buf[off..end]);
        off = end;
    }
    out
}

// ---------------------------------------------------------------------------
// 5G NR ML1 Measurement Database Update (0xB97F) decoder (fgsect/scat spec)
// ---------------------------------------------------------------------------

/// Convert Qualcomm Q7 fixed-point dBm/dB value per `fgsect/scat` `parse_float_q7`.
pub fn parse_float_q7(data: u32) -> f64 {
    if data == 0 {
        return 0.0;
    }
    let integer = ((data >> 7) & 0xff) as u8;
    let frac = (data & 0x7f) as f64;
    let neg = i32::from(integer ^ 0xff) + 1;
    -(neg as f64) + frac * 0.007_812_5
}

fn q7_to_centi(raw: u32) -> Option<i32> {
    if raw == 0 || raw == u32::MAX {
        return None;
    }
    let val = parse_float_q7(raw);
    if !(-200.0..=50.0).contains(&val) {
        return None;
    }
    Some((val * 100.0).round() as i32)
}

/// Decode `0xB97F` (`LOG_5GNR_ML1_MEAS_DATABASE_UPDATE`) payload (after 16B DIAG_LOG_F header).
/// Supports v2.7, v2.9, v2.10, and v3.0 per `fgsect/scat` `diagnrlogparser.py`.
/// Returns `Ok((rel_maj, rel_min, cells))` or `Err(note)` with hex preview for unknown versions.
pub fn parse_nr_ml1_meas_db_0xb97f(body: &[u8]) -> Result<(u16, u16, Vec<NrNeighborCell>), String> {
    if body.len() < 4 {
        return Err("0xB97F short header".to_owned());
    }
    let rel_min = u16::from_le_bytes([body[0], body[1]]);
    let rel_maj = u16::from_le_bytes([body[2], body[3]]);

    let (num_layers, mut off, carrier_len, beam_len) = match (rel_maj, rel_min) {
        (2, 7) => {
            if body.len() < 16 {
                return Err("0xB97F v2.7 truncated".to_owned());
            }
            (usize::from(body[4]), 16usize, 32usize, 44usize)
        }
        (2, 9) => {
            if body.len() < 20 {
                return Err("0xB97F v2.9 truncated".to_owned());
            }
            (usize::from(body[8]), 20usize, 32usize, 44usize)
        }
        (2, 10) => {
            if body.len() < 20 {
                return Err("0xB97F v2.10 truncated".to_owned());
            }
            (usize::from(body[8]), 20usize, 32usize, 84usize)
        }
        (3, 0) => {
            if body.len() < 20 {
                return Err("0xB97F v3.0 truncated".to_owned());
            }
            (usize::from(body[8]), 20usize, 40usize, 84usize)
        }
        _ => {
            return Err(format!(
                "0xB97F unknown v{rel_maj}.{rel_min} raw={}",
                hex_preview(body, 32)
            ));
        }
    };

    let mut cells = Vec::new();
    for _ in 0..num_layers.min(16) {
        let Some(car_end) = off.checked_add(carrier_len) else {
            break;
        };
        if car_end > body.len() {
            break;
        }
        let car = &body[off..car_end];
        off = car_end;

        let arfcn = u32::from_le_bytes(car[0..4].try_into().unwrap());
        let (raw_num_cells, serv_cell_index, serv_cell_pci) = if rel_maj == 2 {
            (car[4], car[5], u16::from_le_bytes([car[6], car[7]]))
        } else {
            // v3.0: raster_arfcn(0..4), cc_id(4), num_cells(5), serv_cell_pci(6..8), serv_cell_index(8)
            (car[5], car[8], u16::from_le_bytes([car[6], car[7]]))
        };

        let num_cells = if raw_num_cells == 0xff || raw_num_cells == 0x00 {
            if serv_cell_index > 0 && serv_cell_index < 0xff {
                usize::from(serv_cell_index)
            } else {
                0
            }
        } else {
            usize::from(raw_num_cells)
        };

        for _ in 0..num_cells.min(128) {
            let Some(cell_end) = off.checked_add(16) else {
                return Ok((rel_maj, rel_min, cells));
            };
            if cell_end > body.len() {
                return Ok((rel_maj, rel_min, cells));
            }
            let c = &body[off..cell_end];
            off = cell_end;

            let pci = u16::from_le_bytes([c[0], c[1]]);
            let num_beams = c[4];
            let rsrp_q7 = u32::from_le_bytes(c[8..12].try_into().unwrap());
            let rsrq_q7 = u32::from_le_bytes(c[12..16].try_into().unwrap());

            cells.push(NrNeighborCell {
                arfcn,
                pci,
                is_serving: pci == serv_cell_pci,
                rsrp_centi_dbm: q7_to_centi(rsrp_q7),
                rsrq_centi_db: q7_to_centi(rsrq_q7),
                num_beams,
            });

            let skip = usize::from(num_beams.min(64)).saturating_mul(beam_len);
            let Some(next_off) = off.checked_add(skip) else {
                return Ok((rel_maj, rel_min, cells));
            };
            if next_off > body.len() {
                off = body.len();
            } else {
                off = next_off;
            }
        }
    }

    Ok((rel_maj, rel_min, cells))
}

// ---------------------------------------------------------------------------
// 3GPP TS 24.501 (5GSM) & TS 24.301 (LTE ESM) decoders
// ---------------------------------------------------------------------------

/// TS 24.501 Table 9.11.4.14.1: convert `(unit, value)` to bits per second.
pub fn decode_5g_ambr_rate(unit: u8, value: u16) -> Option<u64> {
    if unit == 0 || unit > 0x19 {
        return None;
    }
    let idx = u32::from(unit - 1);
    let group = idx / 5; // 0=kbps, 1=Mbps, 2=Gbps, 3=Tbps, 4=Pbps
    let step = idx % 5; // 0=1, 1=4, 2=16, 3=64, 4=256
    let base = 1_000u64.saturating_mul(1_000u64.saturating_pow(group));
    let mult = 4u64.saturating_pow(step);
    Some(u64::from(value).saturating_mul(base).saturating_mul(mult))
}

/// Decode 6-byte TS 24.501 Session-AMBR value: `(unit_dl, val_dl_be, unit_ul, val_ul_be)`.
pub fn decode_5g_session_ambr(val: &[u8]) -> Option<(Option<u64>, Option<u64>)> {
    if val.len() < 6 {
        return None;
    }
    let dl = decode_5g_ambr_rate(val[0], u16::from_be_bytes([val[1], val[2]]));
    let ul = decode_5g_ambr_rate(val[3], u16::from_be_bytes([val[4], val[5]]));
    Some((dl, ul))
}

/// TS 24.008 10.5.6.5 + TS 24.301 Table 9.9.4.2.1: decode APN-AMBR (DL/UL bps).
fn decode_eps_ambr_kbps(base: u8, ext: Option<u8>, ext2: Option<u8>) -> Option<u64> {
    let mut kbps: u64 = match base {
        0x00 | 0xff => return Some(0),
        0x01..=0x3f => u64::from(base),
        0x40..=0x7f => 64 + u64::from(base - 0x40) * 8,
        0x80..=0xfe => 576 + u64::from(base - 0x80) * 64,
    };
    if base == 0xfe {
        if let Some(e) = ext {
            match e {
                0x00 => {}
                0x01..=0x4a => kbps = 8_600 + u64::from(e) * 100,
                0x4b..=0xba => kbps = 16_000 + u64::from(e - 0x4a) * 1_000,
                0xbb..=0xfa => kbps = 128_000 + u64::from(e - 0xba) * 2_000,
                _ => {}
            }
        }
        if let Some(e2) = ext2 {
            if (0x01..=0xfe).contains(&e2) {
                kbps = kbps.saturating_add(u64::from(e2) * 256_000);
            }
        }
    }
    Some(kbps)
}

pub fn decode_eps_apn_ambr(val: &[u8]) -> Option<(Option<u64>, Option<u64>)> {
    if val.len() < 2 {
        return None;
    }
    let dl_kbps = decode_eps_ambr_kbps(val[0], val.get(2).copied(), val.get(4).copied());
    let ul_kbps = decode_eps_ambr_kbps(val[1], val.get(3).copied(), val.get(5).copied());
    Some((
        dl_kbps.map(|k| k.saturating_mul(1_000)),
        ul_kbps.map(|k| k.saturating_mul(1_000)),
    ))
}

fn decode_dns_label_string(raw: &[u8]) -> Option<String> {
    if raw.is_empty() {
        return None;
    }
    let mut labels = Vec::new();
    let mut i = 0usize;
    while i < raw.len() {
        let l = raw[i] as usize;
        if l == 0 {
            break;
        }
        if i + 1 + l > raw.len() {
            let s = std::str::from_utf8(raw).ok()?.trim_matches('\0').trim();
            return (!s.is_empty() && s.is_ascii()).then(|| s.to_owned());
        }
        let part = std::str::from_utf8(&raw[i + 1..i + 1 + l]).ok()?;
        if !part.is_ascii() {
            return None;
        }
        labels.push(part);
        i += 1 + l;
    }
    (!labels.is_empty()).then(|| labels.join("."))
}

/// Extract QFI (preferring default QoS rule DQR=1) from TS 24.501 Authorized QoS rules.
fn parse_qos_rules_qfi(rules: &[u8]) -> Option<u8> {
    let mut i = 0usize;
    let mut first_qfi = None;
    while i + 3 <= rules.len() {
        let rule_len = u16::from_be_bytes([rules[i + 1], rules[i + 2]]) as usize;
        let start = i + 3;
        let Some(end) = start.checked_add(rule_len) else {
            break;
        };
        if end > rules.len() || rule_len < 1 {
            break;
        }
        let body = &rules[start..end];
        let op = (body[0] >> 5) & 0x07;
        let dqr = (body[0] >> 4) & 0x01 == 1;
        let num_pf = (body[0] & 0x0f) as usize;
        let mut p = 1usize;
        let mut ok = true;
        if op == 1 || op == 3 || op == 4 {
            for _ in 0..num_pf {
                if p + 2 > body.len() {
                    ok = false;
                    break;
                }
                let pf_len = body[p + 1] as usize;
                p = p.saturating_add(2 + pf_len);
                if p > body.len() {
                    ok = false;
                    break;
                }
            }
        } else if op == 5 {
            p = p.saturating_add(num_pf);
        }
        if ok && (op == 1 || op == 3 || op == 4 || op == 5 || op == 6) && p + 2 <= body.len() {
            let qfi = body[p + 1] & 0x3f;
            if dqr {
                return Some(qfi);
            }
            if first_qfi.is_none() {
                first_qfi = Some(qfi);
            }
        }
        i = end;
    }
    first_qfi
}

/// Extract `(five_qi, qfi)` from TS 24.501 Authorized QoS flow descriptions (IEI 0x79).
fn parse_qos_flow_desc_5qi(descs: &[u8]) -> (Option<u8>, Option<u8>) {
    let mut i = 0usize;
    let mut out_qfi = None;
    while i + 3 <= descs.len() {
        let qfi = descs[i] & 0x3f;
        let num_params = (descs[i + 2] & 0x3f) as usize;
        i += 3;
        if out_qfi.is_none() {
            out_qfi = Some(qfi);
        }
        for _ in 0..num_params {
            if i + 2 > descs.len() {
                return (None, out_qfi);
            }
            let param_id = descs[i];
            let param_len = descs[i + 1] as usize;
            i += 2;
            if i + param_len > descs.len() {
                return (None, out_qfi);
            }
            if param_id == 0x01 && param_len == 1 {
                return (Some(descs[i]), Some(qfi));
            }
            i += param_len;
        }
    }
    (None, out_qfi)
}

/// Walk optional TS 24.501 5GSM IEs starting at `rest`.
fn parse_5gsm_optional_ies(
    mut rest: &[u8],
    dl_ambr: &mut Option<u64>,
    ul_ambr: &mut Option<u64>,
    five_qi: &mut Option<u8>,
    qfi: &mut Option<u8>,
    dnn: &mut Option<String>,
) {
    while !rest.is_empty() {
        let iei = rest[0];
        // Half-octet TV (1 byte total) per TS 24.501.
        if iei >= 0x80 {
            rest = &rest[1..];
            continue;
        }
        // Fixed 2-byte TV (5GSM cause 0x59, RQ timer 0x50).
        if iei == 0x59 || iei == 0x50 {
            if rest.len() < 2 {
                break;
            }
            rest = &rest[2..];
            continue;
        }
        // TLV-E (2-byte BE length): 0x77..=0x7F in TS 24.501 5GSM.
        if (0x77..=0x7f).contains(&iei) {
            if rest.len() < 3 {
                break;
            }
            let len = u16::from_be_bytes([rest[1], rest[2]]) as usize;
            if rest.len() < 3 + len {
                break;
            }
            let val = &rest[3..3 + len];
            match iei {
                0x79 => {
                    let (fqi, dqfi) = parse_qos_flow_desc_5qi(val);
                    if five_qi.is_none() {
                        *five_qi = fqi;
                    }
                    if qfi.is_none() {
                        *qfi = dqfi;
                    }
                }
                0x7a => {
                    if qfi.is_none() {
                        *qfi = parse_qos_rules_qfi(val);
                    }
                }
                _ => {}
            }
            rest = &rest[3 + len..];
            continue;
        }
        // Standard TLV (1-byte length).
        if rest.len() < 2 {
            break;
        }
        let len = rest[1] as usize;
        if rest.len() < 2 + len {
            break;
        }
        let val = &rest[2..2 + len];
        match iei {
            0x2a => {
                if let Some((dl, ul)) = decode_5g_session_ambr(val) {
                    if dl.is_some() {
                        *dl_ambr = dl;
                    }
                    if ul.is_some() {
                        *ul_ambr = ul;
                    }
                }
            }
            0x25 => {
                if dnn.is_none() {
                    *dnn = decode_dns_label_string(val);
                }
            }
            _ => {}
        }
        rest = &rest[2 + len..];
    }
}

/// Decode a TS 24.501 5GSM message (`0xC2` Establishment Accept or `0xC9` Modification Command).
pub fn decode_5gsm_nas(nas: &[u8], log_id: u16, now_unix: u64) -> Option<DiagCapture> {
    if nas.len() < 4 || nas[0] != EPD_5GSM {
        return None;
    }
    let pdu_session_id = Some(nas[1]);
    let msg_type = nas[3];
    let mut dl_ambr = None;
    let mut ul_ambr = None;
    let mut five_qi = None;
    let mut qfi = None;
    let mut dnn = None;

    let source = match msg_type {
        MSG_5GSM_PDU_SESSION_EST_ACCEPT => {
            if nas.len() < 8 {
                return None;
            }
            // byte 4: selected PDU session type / SSC mode.
            let rules_len = u16::from_be_bytes([nas[5], nas[6]]) as usize;
            let rules_end = 7usize.checked_add(rules_len)?;
            if rules_end + 1 > nas.len() {
                return None;
            }
            qfi = parse_qos_rules_qfi(&nas[7..rules_end]);
            let ambr_len = nas[rules_end] as usize;
            let ambr_start = rules_end + 1;
            let ambr_end = ambr_start.checked_add(ambr_len)?;
            if ambr_end > nas.len() {
                return None;
            }
            if let Some((dl, ul)) = decode_5g_session_ambr(&nas[ambr_start..ambr_end]) {
                dl_ambr = dl;
                ul_ambr = ul;
            }
            parse_5gsm_optional_ies(
                &nas[ambr_end..],
                &mut dl_ambr,
                &mut ul_ambr,
                &mut five_qi,
                &mut qfi,
                &mut dnn,
            );
            "5GSM 0xC2"
        }
        MSG_5GSM_PDU_SESSION_MOD_COMMAND => {
            parse_5gsm_optional_ies(
                &nas[4..],
                &mut dl_ambr,
                &mut ul_ambr,
                &mut five_qi,
                &mut qfi,
                &mut dnn,
            );
            "5GSM 0xC9"
        }
        _ => return None,
    };

    if dl_ambr.is_none() && ul_ambr.is_none() && five_qi.is_none() && qfi.is_none() {
        return None;
    }
    let summary = format!(
        "{source} (id={:#06x} psi={} dnn={} ambr={} qos={})",
        log_id,
        pdu_session_id.unwrap_or(0),
        dnn.as_deref().unwrap_or("-"),
        match (dl_ambr, ul_ambr) {
            (Some(d), Some(u)) => format!("{}/{}", format_bps(d), format_bps(u)),
            _ => "-".to_owned(),
        },
        five_qi.map_or_else(
            || qfi.map_or("-".to_owned(), |q| format!("QFI={q}")),
            |f| format!("5QI={f}"),
        )
    );
    Some(DiagCapture {
        source: source.to_owned(),
        log_id,
        timestamp_unix: now_unix,
        is_5g: true,
        pdu_session_id,
        apn_or_dnn: dnn,
        dl_ambr_bps: dl_ambr,
        ul_ambr_bps: ul_ambr,
        five_qi,
        qfi,
        qci: None,
        summary,
    })
}

/// Unwrap 5GMM `DL NAS Transport (0x68)` if it carries an N1 SM (`0x01`) 5GSM payload.
fn unwrap_5gmm_to_5gsm(nas: &[u8]) -> Option<&[u8]> {
    if nas.len() < 7 || nas[0] != EPD_5GMM || nas[1] != 0x00 || nas[2] != MSG_5GMM_DL_NAS_TRANSPORT {
        return None;
    }
    let container_type = nas[3] & 0x0f;
    if container_type != 0x01 {
        return None;
    }
    let len = u16::from_be_bytes([nas[4], nas[5]]) as usize;
    nas.get(6..6 + len)
}

/// Decode a TS 24.301 LTE ESM `0xC1` (Activate Default EPS Bearer Context Request).
pub fn decode_lte_esm_nas(nas: &[u8], log_id: u16, now_unix: u64) -> Option<DiagCapture> {
    if nas.len() < 6 {
        return None;
    }
    let pd = nas[0] & 0x0f;
    let ebi = (nas[0] >> 4) & 0x0f;
    if pd != PD_EPS_SESSION_MGMT || nas[2] != MSG_ESM_ACT_DEFAULT_BEARER_REQ {
        return None;
    }
    // Mandatory LV: EPS QoS (byte 0 of value is QCI).
    let qos_len = nas[3] as usize;
    let qos_end = 4usize.checked_add(qos_len)?;
    if qos_len < 1 || qos_end > nas.len() {
        return None;
    }
    let qci = Some(nas[4]);

    // Mandatory LV: APN.
    if qos_end >= nas.len() {
        return None;
    }
    let apn_len = nas[qos_end] as usize;
    let apn_start = qos_end + 1;
    let apn_end = apn_start.checked_add(apn_len)?;
    if apn_end > nas.len() {
        return None;
    }
    let apn = decode_dns_label_string(&nas[apn_start..apn_end]);

    // Mandatory LV: PDN address.
    if apn_end >= nas.len() {
        return None;
    }
    let pdn_len = nas[apn_end] as usize;
    let mut rest = nas.get(apn_end + 1 + pdn_len..)?;

    let mut dl_ambr = None;
    let mut ul_ambr = None;
    while !rest.is_empty() {
        let iei = rest[0];
        if iei >= 0x80 {
            rest = &rest[1..];
            continue;
        }
        if iei == 0x58 || iei == 0x31 {
            if rest.len() < 2 {
                break;
            }
            rest = &rest[2..];
            continue;
        }
        if iei == 0x7b {
            if rest.len() < 3 {
                break;
            }
            let len = u16::from_be_bytes([rest[1], rest[2]]) as usize;
            if rest.len() < 3 + len {
                break;
            }
            rest = &rest[3 + len..];
            continue;
        }
        if rest.len() < 2 {
            break;
        }
        let len = rest[1] as usize;
        if rest.len() < 2 + len {
            break;
        }
        if iei == 0x5e {
            if let Some((dl, ul)) = decode_eps_apn_ambr(&rest[2..2 + len]) {
                dl_ambr = dl;
                ul_ambr = ul;
            }
        }
        rest = &rest[2 + len..];
    }

    let summary = format!(
        "LTE ESM 0xC1 (id={:#06x} ebi={ebi} apn={} QCI={} ambr={})",
        log_id,
        apn.as_deref().unwrap_or("-"),
        qci.map_or("-".to_owned(), |q| q.to_string()),
        match (dl_ambr, ul_ambr) {
            (Some(d), Some(u)) => format!("{}/{}", format_bps(d), format_bps(u)),
            _ => "-".to_owned(),
        },
    );
    Some(DiagCapture {
        source: "LTE ESM 0xC1".to_owned(),
        log_id,
        timestamp_unix: now_unix,
        is_5g: false,
        pdu_session_id: Some(ebi),
        apn_or_dnn: apn,
        dl_ambr_bps: dl_ambr,
        ul_ambr_bps: ul_ambr,
        five_qi: None,
        qfi: None,
        qci,
        summary,
    })
}

/// Extract `(log_id, body)` from a `0x10` (`DIAG_LOG_F`, 16B header) or `0x9E`
/// (`DIAG_LOG_ENHD_F`, 24B header) packet, unwrapping any `0x98` multi-radio wrapper.
///
/// Encrypted `0x9E` bodies are returned unmodified — decryption is never attempted.
pub fn extract_diag_log_id_and_body(pkt: &[u8]) -> Option<(u16, &[u8])> {
    let pkt = unwrap_diag_packet(pkt);
    match pkt.first().copied()? {
        DIAG_LOG_F => {
            if pkt.len() < 16 {
                return None;
            }
            let log_id = u16::from_le_bytes([pkt[6], pkt[7]]);
            Some((log_id, &pkt[16..]))
        }
        DIAG_LOG_ENHD_F => {
            if pkt.len() < 24 {
                return None;
            }
            let item_len = u16::from_le_bytes([pkt[20], pkt[21]]) as usize;
            let log_id = u16::from_le_bytes([pkt[22], pkt[23]]);
            let body = &pkt[24..];
            // item_len covers item_len(2) + log_id(2) + body. Trim to item_len when
            // plausible so trailing bytes are excluded, but tolerate variant length
            // fields on SM8750 rather than dropping the packet.
            if item_len >= 4 {
                let body_len = item_len - 4;
                if body_len <= body.len() {
                    return Some((log_id, &body[..body_len]));
                }
            }
            Some((log_id, body))
        }
        _ => None,
    }
}

/// Decoded DIAG log event produced from a `0x10` or `0x9E` log packet.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum DiagLogEvent {
    NasCapture(DiagCapture),
    NrMeas {
        cells: Vec<NrNeighborCell>,
        note: String,
    },
    NrMeasNote(String),
}

/// Decode a raw (un-HDLC'd) `0x10` or `0x9E` log packet into a `DiagLogEvent` when relevant.
pub fn decode_diag_log_event(pkt: &[u8], now_unix: u64) -> Option<DiagLogEvent> {
    let (log_id, body) = extract_diag_log_id_and_body(pkt)?;
    match log_id {
        LOG_NR_NAS_5GSM_PLAIN_IN | LOG_NR_NAS_5GSM_PLAIN_OUT => {
            if body.len() < 7 {
                return None;
            }
            decode_5gsm_nas(&body[7..], log_id, now_unix).map(DiagLogEvent::NasCapture)
        }
        LOG_NR_NAS_5GMM_PLAIN_IN | LOG_NR_NAS_5GMM_PLAIN_OUT | LOG_NR_NAS_5GMM_CONTAINER => {
            if body.len() < 7 {
                return None;
            }
            let inner = unwrap_5gmm_to_5gsm(&body[7..])?;
            decode_5gsm_nas(inner, log_id, now_unix).map(DiagLogEvent::NasCapture)
        }
        LOG_LTE_NAS_ESM_PLAIN_IN | LOG_LTE_NAS_ESM_PLAIN_OUT => {
            if body.len() < 4 {
                return None;
            }
            decode_lte_esm_nas(&body[4..], log_id, now_unix).map(DiagLogEvent::NasCapture)
        }
        LOG_NR_ML1_MEAS_DB_UPDATE => match parse_nr_ml1_meas_db_0xb97f(body) {
            Ok((maj, min, cells)) => Some(DiagLogEvent::NrMeas {
                note: format!("0xB97F v{maj}.{min}: {} cells", cells.len()),
                cells,
            }),
            Err(note) => Some(DiagLogEvent::NrMeasNote(note)),
        },
        _ => None,
    }
}

/// Convenience wrapper returning only NAS AMBR/QoS captures.
pub fn decode_diag_log_packet(pkt: &[u8], now_unix: u64) -> Option<DiagCapture> {
    match decode_diag_log_event(pkt, now_unix) {
        Some(DiagLogEvent::NasCapture(cap)) => Some(cap),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// Pure-Rust QRTR 4097 DIAG listener (strict handshake gate, read-only)
// ---------------------------------------------------------------------------

struct DiagQrtrSession {
    cntl_peer: Option<Addr>,
    data_peer: Option<Addr>,
    cmd_peer: Option<Addr>,
    agreed_features: u32,
    feature_done: bool,
    diag_id_done: bool,
    masks_sent: bool,
    proactive_feature_sent: bool,
    diag_id: u8,
    next_diag_id: u32,
    diag_ids: Vec<(String, u32)>,
    cntl_rx: u64,
    last_cntl_cmd: Option<u32>,
    cntl_seen: Vec<String>,
}

impl Default for DiagQrtrSession {
    fn default() -> Self {
        Self {
            cntl_peer: None,
            data_peer: None,
            cmd_peer: None,
            agreed_features: 0,
            feature_done: false,
            diag_id_done: false,
            masks_sent: false,
            proactive_feature_sent: false,
            diag_id: 0,
            next_diag_id: 1, // DIAG_ID_APPS = 1; first assigned remote ID is 2.
            diag_ids: Vec::new(),
            cntl_rx: 0,
            last_cntl_cmd: None,
            cntl_seen: Vec::new(),
        }
    }
}

impl DiagQrtrSession {
    fn reset_cntl(&mut self) {
        self.cntl_peer = None;
        self.data_peer = None;
        self.agreed_features = 0;
        self.feature_done = false;
        self.diag_id_done = false;
        self.masks_sent = false;
        self.proactive_feature_sent = false;
        self.diag_id = 0;
        self.next_diag_id = 1;
        self.diag_ids.clear();
        self.cntl_seen.clear();
    }

    fn record_cntl_seen(&mut self, cmd: u32, len: usize) {
        if self.cntl_seen.len() >= 6 {
            self.cntl_seen.remove(0);
        }
        self.cntl_seen.push(format!("{cmd}({len}B)"));
    }

    fn seen_summary(&self) -> String {
        self.cntl_seen.join(",")
    }

    fn pd_list_summary(&self) -> String {
        self.diag_ids
            .iter()
            .map(|(name, id)| {
                let short = name.rsplit('/').next().unwrap_or(name.as_str());
                format!("{id}:{short}")
            })
            .collect::<Vec<_>>()
            .join(",")
    }

    /// Assign `diag_id` for a modem PD and build the CNTL packets to activate streaming for it:
    /// `[DIAG_ID_RESP, DIAG_MODE(id), BUFFERING_TX_MODE(id)]`.
    fn build_diag_id_activation_pkts(
        &mut self,
        process_name: &str,
        version: u32,
        req_diag_id: u32,
    ) -> (u32, Vec<Vec<u8>>) {
        let assigned = self.assign_diag_id(process_name, version, req_diag_id);
        let id_u8 = u8::try_from(assigned).unwrap_or(0);
        self.diag_id = id_u8;
        self.diag_id_done = true;
        let pkts = vec![
            build_cntl_diag_id_resp(assigned, process_name),
            build_cntl_diag_mode_pkt(id_u8),
            build_cntl_buffering_streaming_pkt(id_u8),
        ];
        (assigned, pkts)
    }

    /// True only when a QRTR `PORT_CTRL` client notification targets our active CNTL peer.
    fn matches_cntl_disconnect(&self, cmd: u32, client: Addr) -> bool {
        match cmd {
            qrtr::TYPE_BYE => self.cntl_peer.is_some_and(|p| p.node == client.node),
            qrtr::TYPE_DEL_CLIENT => self.cntl_peer == Some(client),
            _ => false,
        }
    }

    /// True only when a QRTR `PORT_CTRL` client notification targets our active DATA peer / modem node.
    fn matches_data_disconnect(&self, cmd: u32, client: Addr) -> bool {
        match cmd {
            qrtr::TYPE_BYE => self
                .data_peer
                .or(self.cntl_peer)
                .is_some_and(|p| p.node == client.node),
            qrtr::TYPE_DEL_CLIENT => {
                self.data_peer == Some(client)
                    || (self.data_peer.is_none() && self.cntl_peer == Some(client))
            }
            _ => false,
        }
    }

    /// True only when a QRTR `PORT_CTRL` `TYPE_DEL_SERVER`/`TYPE_BYE` matches `cmd_peer`.
    fn matches_cmd_server_gone(&self, cmd: u32, raw_ctrl: &[u8]) -> bool {
        match cmd {
            qrtr::TYPE_DEL_SERVER => qrtr::try_parse_raw_ctrl(raw_ctrl)
                .is_some_and(|(_, _, _, srv_addr)| self.cmd_peer == Some(srv_addr)),
            qrtr::TYPE_BYE => parse_qrtr_client_ctrl(raw_ctrl)
                .is_some_and(|(_, client)| self.cmd_peer.is_some_and(|p| p.node == client.node)),
            _ => false,
        }
    }

    fn waiting_status(&self) -> String {
        let cmd_s = if self.cmd_peer.is_some() { "yes" } else { "no" };
        let mut parts = vec![format!("cntl_rx={}", self.cntl_rx), format!("cmd={cmd_s}")];
        if let Some(cmd) = self.last_cntl_cmd {
            parts.push(format!("last_cmd={cmd}"));
        }
        if !self.cntl_seen.is_empty() {
            parts.push(format!("seen={}", self.seen_summary()));
        }
        format!("Waiting QRTR 4097 ({})", parts.join(", "))
    }

    fn assign_diag_id(&mut self, process_name: &str, version: u32, req_diag_id: u32) -> u32 {
        if let Some((_, existing)) = self.diag_ids.iter().find(|(n, _)| n == process_name) {
            return *existing;
        }
        let mut id = if version >= 3 && req_diag_id != 0 {
            req_diag_id
        } else {
            self.next_diag_id = self.next_diag_id.saturating_add(1);
            self.next_diag_id
        };
        while self.diag_ids.iter().any(|(_, existing)| *existing == id) {
            id = id.saturating_add(1);
        }
        self.diag_ids.push((process_name.to_owned(), id));
        id
    }

    fn ready_for_masks(&self) -> bool {
        // Match linux-msm/diag router/diag_cntl.c:517-520: send masks right after FEATURE_MASK,
        // without blocking on DIAG_ID(33).
        self.feature_done && !self.masks_sent
    }
}

/// Parse `struct qrtr_ctrl_pkt::client` (Linux `uapi/linux/qrtr.h:42-45`):
/// `cmd` at bytes 0..4, `client.node` at bytes 4..8, `client.port` at bytes 8..12.
/// Used for `QRTR_TYPE_BYE` (port=0) and `QRTR_TYPE_DEL_CLIENT`.
pub fn parse_qrtr_client_ctrl(pkt: &[u8]) -> Option<(u32, Addr)> {
    if pkt.len() < 12 {
        return None;
    }
    let word = |i: usize| u32::from_le_bytes(pkt[i * 4..i * 4 + 4].try_into().unwrap());
    Some((
        word(0),
        Addr {
            node: word(1),
            port: word(2),
        },
    ))
}

fn send_read_only_masks(
    cntl_sock: &Socket,
    cntl_peer: Addr,
    cmd_sock: &Socket,
    cmd_peer: Option<Addr>,
    diag_id: u8,
    features: u32,
) {
    let _ = cntl_sock.send_to(&build_cntl_log_mask_pkt(), cntl_peer);
    let _ = cntl_sock.send_to(&build_cntl_diag_mode_pkt(diag_id), cntl_peer);
    let _ = cntl_sock.send_to(&build_cntl_buffering_streaming_pkt(diag_id), cntl_peer);
    if let Some(cmd_addr) = cmd_peer {
        let cmd = build_log_config_set_mask_cmd();
        let framed = if (features & DIAG_FEATURE_APPS_HDLC_ENCODE) != 0 {
            non_hdlc_encode(&cmd)
        } else {
            hdlc_encode(&cmd)
        };
        let _ = cmd_sock.send_to(&framed, cmd_addr);
    }
}

fn apply_data_chunk(
    chunk: &[u8],
    hdlc: &mut HdlcDecoder,
    state: &Arc<Mutex<DiagState>>,
) {
    let now = unix_now();
    let (nhdlc_frames, consumed) = decode_non_hdlc_frames(chunk);
    let mut raw_frames: Vec<Vec<u8>> = Vec::new();
    if !nhdlc_frames.is_empty() {
        for f in nhdlc_frames {
            raw_frames.push(f.to_vec());
        }
        if consumed < chunk.len() {
            for f in hdlc.push(&chunk[consumed..]) {
                raw_frames.push(f);
            }
        }
    } else {
        for f in hdlc.push(chunk) {
            raw_frames.push(f);
        }
        if raw_frames.is_empty() && !chunk.is_empty() {
            raw_frames.push(chunk.to_vec());
        }
    }

    let mut events = Vec::new();
    let mut cmd_hits: Vec<u8> = Vec::new();
    let mut log_id_hits: Vec<u16> = Vec::new();
    let mut new_sample: Option<String> = None;
    let mut new_9e_sample: Option<String> = None;
    let mut new_9e_enc: u64 = 0;
    let mut new_b97f_sample: Option<String> = None;

    for frame in &raw_frames {
        if frame.is_empty() {
            continue;
        }
        let outer_cmd = frame[0];
        cmd_hits.push(outer_cmd);
        let inner = unwrap_diag_packet(frame);
        if let Some(&inner_cmd) = inner.first() {
            if inner_cmd != outer_cmd {
                cmd_hits.push(inner_cmd);
            }
        }

        if inner.first().copied() == Some(DIAG_LOG_F)
            || inner.first().copied() == Some(DIAG_LOG_ENHD_F)
        {
            if let Some((log_id, body)) = extract_diag_log_id_and_body(inner) {
                log_id_hits.push(log_id);
                let is_enhd = inner[0] == DIAG_LOG_ENHD_F;
                if is_enhd && new_9e_sample.is_none() {
                    new_9e_sample = Some(format!("0x9e: {}", hex_preview(inner, 28)));
                }
                if let Some(ev) = decode_diag_log_event(inner, now) {
                    match &ev {
                        DiagLogEvent::NrMeas { cells, .. } if cells.is_empty() => {
                            if new_b97f_sample.is_none() {
                                new_b97f_sample = Some(format!(
                                    "len={} raw={}",
                                    body.len(),
                                    hex_preview(body, 32)
                                ));
                            }
                        }
                        DiagLogEvent::NrMeasNote(note) => {
                            if new_b97f_sample.is_none() {
                                new_b97f_sample = Some(format!(
                                    "{note} len={} raw={}",
                                    body.len(),
                                    hex_preview(body, 32)
                                ));
                            }
                        }
                        _ => {}
                    }
                    events.push(ev);
                } else if is_enhd {
                    // Secure/encrypted 0x9E body or unsupported inner log_id: never decrypt.
                    new_9e_enc = new_9e_enc.saturating_add(1);
                } else if new_sample.is_none() {
                    new_sample = Some(format!(
                        "{outer_cmd:#04x}->0x10({log_id:#06x}): {}",
                        hex_preview(frame, 24)
                    ));
                }
            }
        } else if new_sample.is_none() {
            new_sample = Some(format!(
                "{outer_cmd:#04x}: {}",
                hex_preview(frame, 24)
            ));
        }
    }

    update_state(state, |s| {
        s.packets_seen = s.packets_seen.saturating_add(1);
        for c in cmd_hits {
            *s.cmd_counts.entry(c).or_insert(0) += 1;
        }
        for id in log_id_hits {
            *s.log_id_counts.entry(id).or_insert(0) += 1;
        }
        if s.b97f_sample_hex.is_none() {
            s.b97f_sample_hex = new_b97f_sample;
        }
        let had_nr_or_ambr = !s.nr_neighbors.is_empty()
            || s.last_capture.as_ref().is_some_and(|c| c.is_5g);
        for ev in events {
            match ev {
                DiagLogEvent::NasCapture(cap) => {
                    s.status = format!("Captured {}", cap.source);
                    s.last_capture = Some(cap);
                }
                DiagLogEvent::NrMeas { cells, note } => {
                    s.nr_neighbors = cells;
                    s.nr_meas_note = Some(note);
                }
                DiagLogEvent::NrMeasNote(note) => {
                    s.nr_meas_note = Some(note);
                }
            }
        }
        s.enhd_enc_count = s.enhd_enc_count.saturating_add(new_9e_enc);
        let already_has_9e_sample = s
            .sample_hex
            .as_deref()
            .is_some_and(|h| h.starts_with("0x9e: "));
        if !had_nr_or_ambr && !already_has_9e_sample {
            if let Some(s9e) = new_9e_sample {
                s.sample_hex = Some(s9e);
            } else if s.sample_hex.is_none() {
                s.sample_hex = new_sample;
            }
        } else if s.sample_hex.is_none() {
            s.sample_hex = new_sample.or(new_9e_sample);
        }
    });
}

fn run_qrtr_diag_loop(stop: Arc<AtomicBool>, state: Arc<Mutex<DiagState>>) {
    let cntl_sock = match Socket::new() {
        Ok(s) => s,
        Err(e) => {
            let denied = matches!(e.kind(), std::io::ErrorKind::PermissionDenied);
            update_state(&state, |s| {
                s.permission_denied = denied;
                s.enabled = false;
                s.status = format!("QRTR CNTL socket failed: {e}");
            });
            return;
        }
    };
    let data_sock = match Socket::new() {
        Ok(s) => s,
        Err(e) => {
            update_state(&state, |s| {
                s.enabled = false;
                s.status = format!("QRTR DATA socket failed: {e}");
            });
            return;
        }
    };
    let cmd_sock = match Socket::new() {
        Ok(s) => s,
        Err(e) => {
            update_state(&state, |s| {
                s.enabled = false;
                s.status = format!("QRTR CMD socket failed: {e}");
            });
            return;
        }
    };
    let dci_sock = match Socket::new() {
        Ok(s) => s,
        Err(e) => {
            update_state(&state, |s| {
                s.enabled = false;
                s.status = format!("QRTR DCI socket failed: {e}");
            });
            return;
        }
    };

    // Follow linux-msm/diag router/peripheral-qrtr.c:317-320 exactly:
    // publish CNTL(0), DATA(2), and DCI(4); lookup modem CMD(1), passing DIAG instance in `version`.
    if let Err(e) = cntl_sock.publish_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_CNTL,
        0,
    ) {
        update_state(&state, |s| {
            s.enabled = false;
            s.status = format!("QRTR publish CNTL(0) failed: {e}");
        });
        return;
    }
    if let Err(e) = data_sock.publish_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_DATA,
        0,
    ) {
        let _ = cntl_sock.unpublish_raw(
            DIAG_QRTR_SERVICE_ID,
            DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_CNTL,
            0,
        );
        update_state(&state, |s| {
            s.enabled = false;
            s.status = format!("QRTR publish DATA(2) failed: {e}");
        });
        return;
    }
    if let Err(e) = dci_sock.publish_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_DCI,
        0,
    ) {
        let _ = data_sock.unpublish_raw(
            DIAG_QRTR_SERVICE_ID,
            DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_DATA,
            0,
        );
        let _ = cntl_sock.unpublish_raw(
            DIAG_QRTR_SERVICE_ID,
            DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_CNTL,
            0,
        );
        update_state(&state, |s| {
            s.enabled = false;
            s.status = format!("QRTR publish DCI(4) failed: {e}");
        });
        return;
    }
    let _ = cmd_sock.lookup_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_CMD,
        0,
    );

    let mut session = DiagQrtrSession::default();
    let mut hdlc = HdlcDecoder::default();
    let mut buf = vec![0u8; 16384];
    update_state(&state, |s| {
        s.status = session.waiting_status();
    });

    while !stop.load(Ordering::Relaxed) {
        let mut pfds = [
            libc::pollfd {
                fd: cntl_sock.raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: data_sock.raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: cmd_sock.raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: dci_sock.raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        // SAFETY: pfds points to 4 valid pollfd structs.
        let rc = unsafe { libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, 200) };
        if rc < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            break;
        }
        if rc == 0 {
            continue;
        }

        // 1) CNTL socket: wait strictly for modem FEATURE_MASK(8) and DIAG_ID(33).
        if (pfds[0].revents & libc::POLLIN) != 0 {
            if let Ok((n, from)) = cntl_sock.recv_from(&mut buf) {
                if from.port == qrtr::PORT_CTRL {
                    if let Some((cmd, client)) = parse_qrtr_client_ctrl(&buf[..n]) {
                        if session.matches_cntl_disconnect(cmd, client) {
                            session.reset_cntl();
                            let waiting = session.waiting_status();
                            update_state(&state, |s| {
                                s.connected = false;
                                s.handshake_done = false;
                                s.status = format!("Modem disconnected; {waiting}");
                            });
                        }
                    }
                } else if n > 0 {
                    session.cntl_rx = session.cntl_rx.saturating_add(1);
                    session.cntl_peer = Some(from);
                    let mut saw_known_step = false;
                    if n < 8 {
                        if !session.feature_done && !session.masks_sent {
                            let waiting = session.waiting_status();
                            update_state(&state, |s| {
                                s.connected = true;
                                s.status = format!("{waiting} (short={n}B)");
                            });
                        }
                    }
                    for sub in split_cntl_packets(&buf[..n]) {
                        let cmd = u32::from_le_bytes(sub[0..4].try_into().unwrap());
                        session.last_cntl_cmd = Some(cmd);
                        session.record_cntl_seen(cmd, sub.len());
                        match cmd {
                            DIAG_CNTL_CMD_FEATURE_MASK => {
                                if let Some(modem_mask) = parse_cntl_feature_mask(sub) {
                                    saw_known_step = true;
                                    let agreed = negotiate_feature_mask(
                                        modem_mask,
                                        session.cmd_peer.is_some(),
                                    );
                                    session.agreed_features = agreed;
                                    session.feature_done = true;
                                    let resp = build_cntl_feature_mask_pkt(agreed);
                                    let _ = cntl_sock.send_to(&resp, from);
                                    if session.ready_for_masks() {
                                        send_read_only_masks(
                                            &cntl_sock,
                                            from,
                                            &cmd_sock,
                                            session.cmd_peer,
                                            session.diag_id,
                                            session.agreed_features,
                                        );
                                        session.masks_sent = true;
                                    }
                                    let seen = session.seen_summary();
                                    update_state(&state, |s| {
                                        s.connected = true;
                                        s.handshake_done = true;
                                        s.status = format!(
                                            "Listening QRTR 4097 (fm={agreed:#x}, diag_id={}, seen={seen})",
                                            session.diag_id
                                        );
                                    });
                                }
                            }
                            DIAG_CNTL_CMD_DIAG_ID => {
                                if let Some((ver, req_id, proc_name)) =
                                    parse_diag_id_req(sub, session.agreed_features)
                                {
                                    saw_known_step = true;
                                    let (_assigned, pkts) = session
                                        .build_diag_id_activation_pkts(&proc_name, ver, req_id);
                                    for pkt in pkts {
                                        let _ = cntl_sock.send_to(&pkt, from);
                                    }
                                    if !session.masks_sent {
                                        let _ = cntl_sock.send_to(&build_cntl_log_mask_pkt(), from);
                                        if let Some(cmd_addr) = session.cmd_peer {
                                            let cmd = build_log_config_set_mask_cmd();
                                            let framed = if (session.agreed_features & DIAG_FEATURE_APPS_HDLC_ENCODE) != 0 {
                                                non_hdlc_encode(&cmd)
                                            } else {
                                                hdlc_encode(&cmd)
                                            };
                                            let _ = cmd_sock.send_to(&framed, cmd_addr);
                                        }
                                        session.masks_sent = true;
                                    } else {
                                        let _ = cntl_sock.send_to(&build_cntl_log_mask_pkt(), from);
                                    }
                                    let seen = session.seen_summary();
                                    let ids = session.pd_list_summary();
                                    update_state(&state, |s| {
                                        s.connected = true;
                                        s.handshake_done = true;
                                        s.status = format!(
                                            "Listening QRTR 4097 (ids={ids}, seen={seen})",
                                        );
                                    });
                                }
                            }
                            DIAG_CNTL_CMD_NUM_PRESETS => {
                                if !session.feature_done && !session.masks_sent && !session.proactive_feature_sent {
                                    saw_known_step = true;
                                    let default_mask = negotiate_feature_mask(
                                        u32::MAX,
                                        session.cmd_peer.is_some(),
                                    );
                                    session.agreed_features = default_mask;
                                    let _ = cntl_sock.send_to(&build_cntl_feature_mask_pkt(default_mask), from);
                                    send_read_only_masks(
                                        &cntl_sock,
                                        from,
                                        &cmd_sock,
                                        session.cmd_peer,
                                        session.diag_id,
                                        default_mask,
                                    );
                                    session.proactive_feature_sent = true;
                                    session.masks_sent = true;
                                    let seen = session.seen_summary();
                                    update_state(&state, |s| {
                                        s.connected = true;
                                        s.handshake_done = true;
                                        s.status = format!("Listening QRTR 4097 (proactive, seen={seen})");
                                    });
                                }
                            }
                            DIAG_CNTL_CMD_REGISTER | DIAG_CNTL_CMD_DEREGISTER => {}
                            other => {
                                if !session.feature_done && !session.masks_sent {
                                    let cmd_s = if session.cmd_peer.is_some() { "yes" } else { "no" };
                                    let seen = session.seen_summary();
                                    update_state(&state, |s| {
                                        s.connected = true;
                                        s.status = format!(
                                            "CNTL rx={} cmd={cmd_s} last_cmd={other} seen={seen}",
                                            session.cntl_rx
                                        );
                                    });
                                }
                            }
                        }
                    }
                    if n >= 8 && !saw_known_step && !session.feature_done && !session.masks_sent {
                        let waiting = session.waiting_status();
                        update_state(&state, |s| {
                            s.connected = true;
                            s.status = waiting;
                        });
                    }
                }
            }
        }

        // 2) DATA socket: non-HDLC (or HDLC fallback) log packets.
        if (pfds[1].revents & libc::POLLIN) != 0 {
            if let Ok((n, from)) = data_sock.recv_from(&mut buf) {
                if from.port == qrtr::PORT_CTRL {
                    if let Some((cmd, client)) = parse_qrtr_client_ctrl(&buf[..n]) {
                        if session.matches_data_disconnect(cmd, client) {
                            session.data_peer = None;
                            update_state(&state, |s| {
                                s.connected = false;
                            });
                        }
                    }
                } else if n > 0 {
                    session.data_peer = Some(from);
                    apply_data_chunk(&buf[..n], &mut hdlc, &state);
                }
            }
        }

        // 3) CMD socket: server discovery for modem CMD(1) + responses.
        if (pfds[2].revents & libc::POLLIN) != 0 {
            if let Ok((n, from)) = cmd_sock.recv_from(&mut buf) {
                if from.port == qrtr::PORT_CTRL {
                    if let Some((cmd, svc, _raw_inst, addr)) = qrtr::try_parse_raw_ctrl(&buf[..n]) {
                        match cmd {
                            qrtr::TYPE_NEW_SERVER if svc == DIAG_QRTR_SERVICE_ID && addr.port != 0 => {
                                session.cmd_peer = Some(addr);
                                // If handshake already completed before CMD appeared, send 0x73 once.
                                if session.masks_sent {
                                    let log_cmd = build_log_config_set_mask_cmd();
                                    let framed = if (session.agreed_features & DIAG_FEATURE_APPS_HDLC_ENCODE) != 0 {
                                        non_hdlc_encode(&log_cmd)
                                    } else {
                                        hdlc_encode(&log_cmd)
                                    };
                                    let _ = cmd_sock.send_to(&framed, addr);
                                } else if !session.feature_done && !session.masks_sent {
                                    let waiting = session.waiting_status();
                                    update_state(&state, |s| {
                                        s.status = waiting;
                                    });
                                }
                            }
                            qrtr::TYPE_DEL_SERVER | qrtr::TYPE_BYE
                                if session.matches_cmd_server_gone(cmd, &buf[..n]) =>
                            {
                                session.cmd_peer = None;
                                if !session.feature_done && !session.masks_sent {
                                    let waiting = session.waiting_status();
                                    update_state(&state, |s| {
                                        s.status = waiting;
                                    });
                                }
                            }
                            _ => {}
                        }
                    }
                } else if n > 0 {
                    apply_data_chunk(&buf[..n], &mut hdlc, &state);
                }
            }
        }

        // 4) DCI socket: drain traffic silently (published solely to match diag-router).
        if (pfds[3].revents & libc::POLLIN) != 0 {
            let _ = dci_sock.recv_from(&mut buf);
        }
    }

    // Always unpublish and remove lookup on clean stop.
    let _ = cmd_sock.remove_lookup_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_CMD,
        0,
    );
    let _ = dci_sock.unpublish_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_DCI,
        0,
    );
    let _ = data_sock.unpublish_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_DATA,
        0,
    );
    let _ = cntl_sock.unpublish_raw(
        DIAG_QRTR_SERVICE_ID,
        DIAG_QRTR_MODEM_BASE + DIAG_QRTR_INST_CNTL,
        0,
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    fn wrap_diag_log(log_id: u16, body: &[u8]) -> Vec<u8> {
        let len2 = (body.len() + 12) as u16;
        let len1 = len2;
        let mut pkt = Vec::with_capacity(16 + body.len());
        pkt.push(DIAG_LOG_F);
        pkt.push(0); // reserved
        pkt.extend_from_slice(&len1.to_le_bytes());
        pkt.extend_from_slice(&len2.to_le_bytes());
        pkt.extend_from_slice(&log_id.to_le_bytes());
        pkt.extend_from_slice(&0u64.to_le_bytes()); // timestamp
        pkt.extend_from_slice(body);
        pkt
    }

    fn wrap_enhd_log(log_id: u16, body: &[u8]) -> Vec<u8> {
        let mut pkt = vec![0u8; 24];
        pkt[0] = DIAG_LOG_ENHD_F;
        pkt[1] = 1; // version/flags field
        pkt[12..16].copy_from_slice(&42u32.to_le_bytes()); // seqnr
        pkt[20..22].copy_from_slice(&((body.len() + 4) as u16).to_le_bytes()); // item_len
        pkt[22..24].copy_from_slice(&log_id.to_le_bytes()); // log_id at [22..24]
        pkt.extend_from_slice(body);
        pkt
    }

    fn encode_q7_neg(val: f64) -> u32 {
        // Inverse of parse_float_q7 for negative dBm/dB values.
        let floor = val.floor();
        let frac = ((val - floor) * 128.0).round() as u32;
        let neg = (-floor) as u32;
        let integer = ((neg - 1) ^ 0xff) & 0xff;
        (integer << 7) | (frac & 0x7f)
    }

    #[test]
    fn decodes_5g_ambr_table_and_hdlc_round_trip() {
        assert_eq!(decode_5g_ambr_rate(0x06, 500), Some(500_000_000)); // 500 Mbps
        assert_eq!(decode_5g_ambr_rate(0x06, 100), Some(100_000_000)); // 100 Mbps
        assert_eq!(decode_5g_ambr_rate(0x01, 256), Some(256_000)); // 256 kbps
        assert_eq!(decode_5g_ambr_rate(0x0b, 2), Some(2_000_000_000)); // 2 Gbps
        assert_eq!(decode_5g_ambr_rate(0x00, 10), None);

        let payload = b"\x10\x00\x7e\x7dTEST";
        let encoded = hdlc_encode(payload);
        assert_eq!(encoded.last(), Some(&NHDLC_FLAG));
        let mut dec = HdlcDecoder::default();
        assert_eq!(dec.push(&encoded), vec![payload.to_vec()]);

        let nhdlc = non_hdlc_encode(payload);
        assert_eq!(decode_non_hdlc_frame(&nhdlc), Some(payload.as_slice()));

        let mask_cmd = build_log_config_set_mask_cmd();
        assert_eq!(u32::from_le_bytes(mask_cmd[0..4].try_into().unwrap()), 0x73);
        assert_eq!(u32::from_le_bytes(mask_cmd[4..8].try_into().unwrap()), 3);
        assert_eq!(u32::from_le_bytes(mask_cmd[8..12].try_into().unwrap()), 0x0b);
        assert!(u32::from_le_bytes(mask_cmd[12..16].try_into().unwrap()) >= 0x0980);
        let mask = &mask_cmd[16..];
        assert_ne!(mask[0x00e2 / 8] & (1 << (0x00e2 % 8)), 0);
        assert_ne!(mask[0x0800 / 8] & (1 << (0x0800 % 8)), 0);
        assert_ne!(mask[0x097f / 8] & (1 << (0x097f % 8)), 0);
    }

    #[test]
    fn decodes_0xb97f_v3_0_and_handles_unknown_version_safely() {
        let rsrp_serv = encode_q7_neg(-88.50);
        let rsrq_serv = encode_q7_neg(-10.25);
        let rsrp_nbr = encode_q7_neg(-95.75);
        let rsrq_nbr = encode_q7_neg(-12.50);

        assert!((parse_float_q7(rsrp_serv) - (-88.50)).abs() < 0.01);
        assert!((parse_float_q7(rsrq_nbr) - (-12.50)).abs() < 0.01);

        let mut body = Vec::new();
        // Version 3.0: rel_min=0, rel_maj=3
        body.extend_from_slice(&0u16.to_le_bytes());
        body.extend_from_slice(&3u16.to_le_bytes());
        // Shared header v3.0 (16B): unknown(4), num_layers=1(1), ssb_per(1), null(2), freq_off(4), timing_off(4)
        body.extend_from_slice(&0u32.to_le_bytes());
        body.push(1); // num_layers
        body.push(20); // ssb_periodicity
        body.extend_from_slice(&0u16.to_le_bytes());
        body.extend_from_slice(&0u32.to_le_bytes());
        body.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(body.len(), 20);

        // Carrier header v3.0 (40B)
        let mut car = vec![0u8; 40];
        car[0..4].copy_from_slice(&627_264u32.to_le_bytes()); // raster_arfcn (n78)
        car[4] = 0; // cc_id
        car[5] = 2; // num_cells
        car[6..8].copy_from_slice(&331u16.to_le_bytes()); // serv_cell_pci
        car[8] = 0; // serv_cell_index
        body.extend_from_slice(&car);

        // Cell 0 (serving PCI=331, 1 beam of 84B)
        body.extend_from_slice(&331u16.to_le_bytes());
        body.extend_from_slice(&100u16.to_le_bytes()); // pbch_sfn
        body.push(1); // num_beams
        body.extend_from_slice(&[0u8; 3]);
        body.extend_from_slice(&rsrp_serv.to_le_bytes());
        body.extend_from_slice(&rsrq_serv.to_le_bytes());
        body.extend_from_slice(&[0u8; 84]); // beam 0

        // Cell 1 (neighbor PCI=412, 0 beams)
        body.extend_from_slice(&412u16.to_le_bytes());
        body.extend_from_slice(&101u16.to_le_bytes());
        body.push(0); // num_beams
        body.extend_from_slice(&[0u8; 3]);
        body.extend_from_slice(&rsrp_nbr.to_le_bytes());
        body.extend_from_slice(&rsrq_nbr.to_le_bytes());

        let pkt = wrap_diag_log(LOG_NR_ML1_MEAS_DB_UPDATE, &body);
        let ev = decode_diag_log_event(&pkt, 1000).unwrap();
        match ev {
            DiagLogEvent::NrMeas { cells, note } => {
                assert_eq!(note, "0xB97F v3.0: 2 cells");
                assert_eq!(cells.len(), 2);
                assert!(cells[0].is_serving);
                assert_eq!(cells[0].arfcn, 627_264);
                assert_eq!(cells[0].pci, 331);
                assert_eq!(cells[0].rsrp_centi_dbm, Some(-8850));
                assert_eq!(cells[0].rsrq_centi_db, Some(-1025));
                assert_eq!(cells[0].num_beams, 1);
                assert!(!cells[1].is_serving);
                assert_eq!(cells[1].pci, 412);
                assert_eq!(cells[1].rsrp_centi_dbm, Some(-9575));
                assert_eq!(cells[1].rsrq_centi_db, Some(-1250));
            }
            other => panic!("unexpected event: {other:?}"),
        }

        // Unknown higher version (e.g. v4.2) must never panic and must report hex preview.
        let mut unk = vec![0x02, 0x00, 0x04, 0x00];
        unk.extend_from_slice(&[0xde, 0xad, 0xbe, 0xef]);
        let err = parse_nr_ml1_meas_db_0xb97f(&unk).unwrap_err();
        assert!(err.contains("unknown v4.2"));
        assert!(err.contains("deadbeef"));
    }

    #[test]
    fn decodes_qrtr_diag_cntl_feature_mask_and_diag_id_handshake() {
        // Feature mask request from modem.
        let modem_features = DIAG_FEATURE_FEATURE_MASK_SUPPORT
            | DIAG_FEATURE_DIAG_MASTER_SETS_COMMON_MASK
            | DIAG_FEATURE_APPS_HDLC_ENCODE
            | DIAG_FEATURE_SOCKETS_ENABLED
            | DIAG_FEATURE_DIAG_ID
            | DIAG_FEATURE_DIAG_ID_FEATURE_MASK;
        let fm_pkt = build_cntl_feature_mask_pkt(modem_features);
        assert_eq!(parse_cntl_feature_mask(&fm_pkt), Some(modem_features));
        let agreed = negotiate_feature_mask(modem_features, false);
        assert_eq!(agreed, modem_features);
        let agreed_with_cmd = negotiate_feature_mask(modem_features | DIAG_FEATURE_REQ_RSP_SUPPORT, true);
        assert_ne!(agreed_with_cmd & DIAG_FEATURE_REQ_RSP_SUPPORT, 0);

        // DIAG_ID v3 request with feature_len=4 and process_name="modem/root_pd".
        let pname = b"modem/root_pd\0";
        let mut id_req = Vec::new();
        id_req.extend_from_slice(&DIAG_CNTL_CMD_DIAG_ID.to_le_bytes());
        id_req.extend_from_slice(&((12 + 4 + pname.len()) as u32).to_le_bytes());
        id_req.extend_from_slice(&3u32.to_le_bytes()); // version=3
        id_req.extend_from_slice(&5u32.to_le_bytes()); // diag_id=5
        id_req.extend_from_slice(&4u32.to_le_bytes()); // feature_len=4
        id_req.extend_from_slice(&[0x01, 0x02, 0x03, 0x04]); // feature_mask
        id_req.extend_from_slice(pname);

        let (ver, req_id, name) = parse_diag_id_req(&id_req, agreed).unwrap();
        assert_eq!(ver, 3);
        assert_eq!(req_id, 5);
        assert_eq!(name, "modem/root_pd");

        // Match linux-msm/diag: masks are ready immediately once FEATURE_MASK arrives (do not block on DIAG_ID).
        let mut sess = DiagQrtrSession::default();
        assert!(!sess.ready_for_masks());
        sess.agreed_features = agreed;
        sess.feature_done = true;
        assert!(sess.ready_for_masks());
        let assigned = sess.assign_diag_id(&name, ver, req_id);
        assert_eq!(assigned, 5);
        sess.diag_id = 5;
        sess.diag_id_done = true;
        assert!(sess.ready_for_masks());
        sess.masks_sent = true;
        assert!(!sess.ready_for_masks());

        let id_resp = build_cntl_diag_id_resp(assigned, &name);
        assert_eq!(u32::from_le_bytes(id_resp[0..4].try_into().unwrap()), DIAG_CNTL_CMD_DIAG_ID);
        assert_eq!(u32::from_le_bytes(id_resp[8..12].try_into().unwrap()), 1); // v1
        assert_eq!(u32::from_le_bytes(id_resp[12..16].try_into().unwrap()), 5);
        assert_eq!(&id_resp[16..], pname);

        // Concatenated CNTL sub-packets.
        let mut combo = fm_pkt.clone();
        combo.extend_from_slice(&id_req);
        let parts = split_cntl_packets(&combo);
        assert_eq!(parts.len(), 2);
        assert_eq!(parts[0], fm_pkt.as_slice());
        assert_eq!(parts[1], id_req.as_slice());
    }

    #[test]
    fn decodes_5gsm_c2_pdu_session_accept_with_ambr_5qi_qfi() {
        let rule = [0x01, 0x00, 0x03, 0x30, 0xff, 0x01];
        let ambr = [0x06, 0x06, 0x01, 0xf4, 0x06, 0x00, 0x64];
        let qfd = [0x79, 0x00, 0x06, 0x01, 0x20, 0x41, 0x01, 0x01, 0x09];
        let dnn = [0x25, 0x06, 0x05, b'3', b'g', b'n', b'e', b't'];

        let mut nas = vec![
            EPD_5GSM, 0x01, 0x01, MSG_5GSM_PDU_SESSION_EST_ACCEPT, 0x11,
            0x00, rule.len() as u8,
        ];
        nas.extend_from_slice(&rule);
        nas.extend_from_slice(&ambr);
        nas.extend_from_slice(&qfd);
        nas.extend_from_slice(&dnn);

        let mut body = vec![1, 0, 0, 0, 15, 2, 0];
        body.extend_from_slice(&nas);
        let pkt = wrap_diag_log(LOG_NR_NAS_5GSM_PLAIN_IN, &body);
        let cap = decode_diag_log_packet(&pkt, 1_766_000_123).unwrap();
        assert!(cap.is_5g);
        assert_eq!(cap.source, "5GSM 0xC2");
        assert_eq!(cap.dl_ambr_bps, Some(500_000_000));
        assert_eq!(cap.ul_ambr_bps, Some(100_000_000));
        assert_eq!(cap.five_qi, Some(9));
        assert_eq!(cap.qfi, Some(1));
        assert_eq!(cap.apn_or_dnn.as_deref(), Some("3gnet"));
        assert_eq!(cap.format_ambr().as_deref(), Some("DL 500.0 Mbps / UL 100.0 Mbps"));
        assert_eq!(cap.format_qos_id().as_deref(), Some("5QI 9 (QFI 1)"));

        let mut tpt = vec![EPD_5GMM, 0x00, MSG_5GMM_DL_NAS_TRANSPORT, 0x01];
        tpt.extend_from_slice(&(nas.len() as u16).to_be_bytes());
        tpt.extend_from_slice(&nas);
        let mut tpt_body = vec![1, 0, 0, 0, 15, 2, 0];
        tpt_body.extend_from_slice(&tpt);
        let tpt_cap = decode_diag_log_packet(&wrap_diag_log(LOG_NR_NAS_5GMM_PLAIN_IN, &tpt_body), 1_766_000_124).unwrap();
        assert_eq!(tpt_cap.dl_ambr_bps, Some(500_000_000));
        assert_eq!(tpt_cap.five_qi, Some(9));
    }

    #[test]
    fn decodes_5gsm_c9_modification_and_lte_esm_c1_qci_apn_ambr() {
        let mod_nas = [
            EPD_5GSM, 0x01, 0x00, MSG_5GSM_PDU_SESSION_MOD_COMMAND,
            0x2a, 0x06, 0x0b, 0x00, 0x01, 0x06, 0x00, 0xc8,
        ];
        let mut mod_body = vec![1, 0, 0, 0, 15, 2, 0];
        mod_body.extend_from_slice(&mod_nas);
        let mcap = decode_diag_log_packet(&wrap_diag_log(LOG_NR_NAS_5GSM_PLAIN_IN, &mod_body), 100).unwrap();
        assert_eq!(mcap.source, "5GSM 0xC9");
        assert_eq!(mcap.dl_ambr_bps, Some(1_000_000_000));
        assert_eq!(mcap.ul_ambr_bps, Some(200_000_000));

        let esm_nas = [
            0x52, 0x01, MSG_ESM_ACT_DEFAULT_BEARER_REQ,
            0x01, 0x09,
            0x06, 0x05, b'3', b'g', b'n', b'e', b't',
            0x05, 0x01, 10, 64, 0, 5,
            0x5e, 0x06, 0xfe, 0xfe, 0xfa, 0x90, 0x01, 0x00,
        ];
        let mut esm_body = vec![1, 15, 0, 0];
        esm_body.extend_from_slice(&esm_nas);
        let lcap = decode_diag_log_packet(&wrap_diag_log(LOG_LTE_NAS_ESM_PLAIN_IN, &esm_body), 200).unwrap();
        assert!(!lcap.is_5g);
        assert_eq!(lcap.source, "LTE ESM 0xC1");
        assert_eq!(lcap.qci, Some(9));
        assert_eq!(lcap.apn_or_dnn.as_deref(), Some("3gnet"));
        assert_eq!(lcap.dl_ambr_bps, Some(512_000_000));
        assert_eq!(lcap.ul_ambr_bps, Some(86_000_000));
        assert_eq!(lcap.format_qos_id().as_deref(), Some("QCI 9"));
    }

    #[test]
    fn diag_monitor_is_disabled_by_default_for_sm8750_safety() {
        let m = DiagMonitor::start();
        let st = m.snapshot();
        assert!(!m.is_enabled());
        assert!(!st.enabled);
        assert!(!st.connected);
        assert!(!st.handshake_done);
        assert!(!st.permission_denied);
        assert!(st.transport.is_none());
        assert!(st.last_capture.is_none());
        assert!(st.nr_neighbors.is_empty());
        assert_eq!(st.status, DIAG_DISABLED_REASON);
    }

    #[test]
    fn ignores_unrelated_qrtr_del_client_and_bye_and_matches_exact_peer() {
        assert_eq!(DIAG_QRTR_INST_DCI, 4);

        let modem_cntl = Addr { node: 3, port: 42 };
        let modem_data = Addr { node: 3, port: 43 };
        let modem_cmd = Addr { node: 3, port: 44 };

        let mut sess = DiagQrtrSession {
            cntl_peer: Some(modem_cntl),
            data_peer: Some(modem_data),
            cmd_peer: Some(modem_cmd),
            agreed_features: DIAG_FEATURE_FEATURE_MASK_SUPPORT,
            feature_done: true,
            diag_id_done: true,
            masks_sent: true,
            diag_id: 2,
            cntl_rx: 2,
            last_cntl_cmd: Some(DIAG_CNTL_CMD_DIAG_ID),
            ..DiagQrtrSession::default()
        };

        // Unrelated local temporary QMI socket closing (struct qrtr_ctrl_pkt::client layout).
        let unrelated_del = qrtr::build_ctrl_packet(qrtr::TYPE_DEL_CLIENT, 1, 0x4005, 0, 0);
        let (cmd, client) = parse_qrtr_client_ctrl(&unrelated_del).unwrap();
        assert_eq!(cmd, qrtr::TYPE_DEL_CLIENT);
        assert_eq!(client, Addr { node: 1, port: 0x4005 });
        assert!(!sess.matches_cntl_disconnect(cmd, client));
        assert!(!sess.matches_data_disconnect(cmd, client));

        // Different port on the modem node must NOT reset CNTL/DATA.
        let other_modem_port = qrtr::build_ctrl_packet(qrtr::TYPE_DEL_CLIENT, 3, 99, 0, 0);
        let (cmd, client) = parse_qrtr_client_ctrl(&other_modem_port).unwrap();
        assert!(!sess.matches_cntl_disconnect(cmd, client));
        assert!(!sess.matches_data_disconnect(cmd, client));
        assert!(sess.feature_done && sess.diag_id_done && sess.masks_sent);

        // Unrelated node BYE must NOT reset CNTL/DATA/CMD.
        let other_bye = qrtr::build_ctrl_packet(qrtr::TYPE_BYE, 7, 0, 0, 0);
        let (cmd, client) = parse_qrtr_client_ctrl(&other_bye).unwrap();
        assert!(!sess.matches_cntl_disconnect(cmd, client));
        assert!(!sess.matches_data_disconnect(cmd, client));
        assert!(!sess.matches_cmd_server_gone(cmd, &other_bye));

        // Unrelated DEL_SERVER must NOT clear cmd_peer.
        let other_del_srv = qrtr::build_ctrl_packet(qrtr::TYPE_DEL_SERVER, 4097, 1, 3, 999);
        assert!(!sess.matches_cmd_server_gone(qrtr::TYPE_DEL_SERVER, &other_del_srv));
        let matching_del_srv = qrtr::build_ctrl_packet(qrtr::TYPE_DEL_SERVER, 4097, 1, 3, 44);
        assert!(sess.matches_cmd_server_gone(qrtr::TYPE_DEL_SERVER, &matching_del_srv));

        // Exact modem CNTL DEL_CLIENT and modem node BYE MUST match.
        let exact_del_cntl = qrtr::build_ctrl_packet(qrtr::TYPE_DEL_CLIENT, 3, 42, 0, 0);
        let (cmd, client) = parse_qrtr_client_ctrl(&exact_del_cntl).unwrap();
        assert!(sess.matches_cntl_disconnect(cmd, client));
        assert!(!sess.matches_data_disconnect(cmd, client));

        let exact_del_data = qrtr::build_ctrl_packet(qrtr::TYPE_DEL_CLIENT, 3, 43, 0, 0);
        let (cmd, client) = parse_qrtr_client_ctrl(&exact_del_data).unwrap();
        assert!(sess.matches_data_disconnect(cmd, client));

        let modem_bye = qrtr::build_ctrl_packet(qrtr::TYPE_BYE, 3, 0, 0, 0);
        let (cmd, client) = parse_qrtr_client_ctrl(&modem_bye).unwrap();
        assert!(sess.matches_cntl_disconnect(cmd, client));
        assert!(sess.matches_data_disconnect(cmd, client));
        assert!(sess.matches_cmd_server_gone(cmd, &modem_bye));

        let status = sess.waiting_status();
        assert!(status.contains("cntl_rx=2"));
        assert!(status.contains("cmd=yes"));
        assert!(status.contains("last_cmd=33"));

        sess.reset_cntl();
        assert_eq!(sess.cntl_peer, None);
        assert_eq!(sess.data_peer, None);
        assert!(!sess.feature_done && !sess.diag_id_done && !sess.masks_sent);
        assert!(!sess.proactive_feature_sent);
        assert!(sess.cntl_seen.is_empty());
        assert!(sess.waiting_status().contains("cntl_rx=2, cmd=yes, last_cmd=33"));
    }

    #[test]
    fn parses_variable_len_feature_mask_and_tracks_cntl_seen() {
        let make_fm = |bytes: &[u8]| {
            let mut p = Vec::new();
            p.extend_from_slice(&DIAG_CNTL_CMD_FEATURE_MASK.to_le_bytes());
            p.extend_from_slice(&((4 + bytes.len()) as u32).to_le_bytes());
            p.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
            p.extend_from_slice(bytes);
            p
        };
        assert_eq!(parse_cntl_feature_mask(&make_fm(&[0x53, 0x80])), Some(0x0000_8053));
        assert_eq!(parse_cntl_feature_mask(&make_fm(&[0x53, 0x80, 0x08])), Some(0x0008_8053));
        assert_eq!(parse_cntl_feature_mask(&make_fm(&[0x53, 0x80, 0x08, 0x00])), Some(0x0008_8053));
        assert_eq!(
            parse_cntl_feature_mask(&make_fm(&[0x53, 0x80, 0x08, 0x00, 0xaa, 0xbb, 0xcc, 0xdd])),
            Some(0x0008_8053)
        );
        assert_eq!(parse_cntl_feature_mask(&make_fm(&[])), None);
        // Truncated payload must be rejected.
        let mut trunc = make_fm(&[0x01, 0x02, 0x03, 0x04]);
        trunc.pop();
        assert_eq!(parse_cntl_feature_mask(&trunc), None);

        // cntl_seen caps at 6 entries and appears in waiting_status().
        let mut sess = DiagQrtrSession::default();
        for (cmd, len) in [(1, 10), (2, 11), (8, 14), (12, 9), (27, 12), (33, 24), (9, 20)] {
            sess.record_cntl_seen(cmd, len);
        }
        assert_eq!(sess.cntl_seen.len(), 6);
        assert_eq!(sess.seen_summary(), "2(11B),8(14B),12(9B),27(12B),33(24B),9(20B)");
        sess.cntl_rx = 7;
        sess.last_cntl_cmd = Some(9);
        assert!(sess.waiting_status().contains("seen=2(11B),8(14B),12(9B),27(12B),33(24B),9(20B)"));
    }

    #[test]
    fn decodes_concatenated_non_hdlc_frames_and_0x98_wrapped_logs() {
        // Build a 0xB800 5GSM 0xC2 log wrapped inside 0x98 (DIAG_MULTI_RADIO_CMD_F, radio_id=1).
        let rule = [0x01, 0x00, 0x03, 0x30, 0xff, 0x01];
        let ambr = [0x06, 0x06, 0x01, 0xf4, 0x06, 0x00, 0x64];
        let qfd = [0x79, 0x00, 0x06, 0x01, 0x20, 0x41, 0x01, 0x01, 0x09];
        let mut nas = vec![EPD_5GSM, 0x01, 0x01, MSG_5GSM_PDU_SESSION_EST_ACCEPT, 0x11, 0x00, rule.len() as u8];
        nas.extend_from_slice(&rule);
        nas.extend_from_slice(&ambr);
        nas.extend_from_slice(&qfd);
        let mut nas_body = vec![1, 0, 0, 0, 15, 2, 0];
        nas_body.extend_from_slice(&nas);
        let log_b800 = wrap_diag_log(LOG_NR_NAS_5GSM_PLAIN_IN, &nas_body);
        let mut ext_b800 = vec![DIAG_MULTI_RADIO_CMD_F, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00];
        ext_b800.extend_from_slice(&log_b800);

        // Build a 0xB97F v3.0 log wrapped inside 0x98 (radio_id=2).
        let rsrp_nbr = encode_q7_neg(-94.0);
        let rsrq_nbr = encode_q7_neg(-11.0);
        let mut ml1_body = vec![0x00, 0x00, 0x03, 0x00]; // v3.0
        ml1_body.extend_from_slice(&[0, 0, 0, 0, 1, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        let mut car = vec![0u8; 40];
        car[0..4].copy_from_slice(&633_984u32.to_le_bytes());
        car[5] = 1;
        car[6..8].copy_from_slice(&100u16.to_le_bytes());
        ml1_body.extend_from_slice(&car);
        ml1_body.extend_from_slice(&222u16.to_le_bytes());
        ml1_body.extend_from_slice(&50u16.to_le_bytes());
        ml1_body.push(0); // 0 beams
        ml1_body.extend_from_slice(&[0u8; 3]);
        ml1_body.extend_from_slice(&rsrp_nbr.to_le_bytes());
        ml1_body.extend_from_slice(&rsrq_nbr.to_le_bytes());
        let log_b97f = wrap_diag_log(LOG_NR_ML1_MEAS_DB_UPDATE, &ml1_body);
        let mut ext_b97f = vec![DIAG_MULTI_RADIO_CMD_F, 0x01, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00];
        ext_b97f.extend_from_slice(&log_b97f);

        // Also append an unknown log_id packet so sample_hex captures it.
        let log_unk = wrap_diag_log(0x1234, &[0xaa, 0xbb, 0xcc, 0xdd]);

        let mut datagram = non_hdlc_encode(&ext_b800);
        datagram.extend_from_slice(&non_hdlc_encode(&ext_b97f));
        datagram.extend_from_slice(&non_hdlc_encode(&log_unk));

        let (frames, consumed) = decode_non_hdlc_frames(&datagram);
        assert_eq!(frames.len(), 3);
        assert_eq!(consumed, datagram.len());

        let state = Arc::new(Mutex::new(DiagState::default()));
        let mut hdlc = HdlcDecoder::default();
        apply_data_chunk(&datagram, &mut hdlc, &state);

        let st = state.lock().unwrap();
        assert_eq!(st.packets_seen, 1);
        assert_eq!(st.cmd_counts.get(&DIAG_MULTI_RADIO_CMD_F), Some(&2));
        assert_eq!(st.cmd_counts.get(&DIAG_LOG_F), Some(&3));
        assert_eq!(st.log_id_counts.get(&LOG_NR_NAS_5GSM_PLAIN_IN), Some(&1));
        assert_eq!(st.log_id_counts.get(&LOG_NR_ML1_MEAS_DB_UPDATE), Some(&1));
        assert_eq!(st.log_id_counts.get(&0x1234), Some(&1));
        assert!(st.format_cmd_counts().contains("0x10:3"));
        assert!(st.format_cmd_counts().contains("0x98:2"));
        assert!(st.format_log_id_counts().contains("0xb97f:1"));
        assert!(st.last_capture.as_ref().unwrap().dl_ambr_bps == Some(500_000_000));
        assert_eq!(st.nr_neighbors.len(), 1);
        assert_eq!(st.nr_neighbors[0].pci, 222);
        assert!(st.sample_hex.as_deref().unwrap().starts_with("0x10->0x10(0x1234):"));
    }

    #[test]
    fn activates_mode_and_buffering_for_each_modem_pd_diag_id() {
        let mut sess = DiagQrtrSession::default();
        let (id1, pkts1) = sess.build_diag_id_activation_pkts("msm/modem/root_pd", 3, 2);
        assert_eq!(id1, 2);
        assert_eq!(pkts1.len(), 3);
        assert_eq!(u32::from_le_bytes(pkts1[0][0..4].try_into().unwrap()), DIAG_CNTL_CMD_DIAG_ID);
        assert_eq!(u32::from_le_bytes(pkts1[1][0..4].try_into().unwrap()), DIAG_CNTL_CMD_DIAG_MODE);
        assert_eq!(*pkts1[1].last().unwrap(), 2);
        assert_eq!(u32::from_le_bytes(pkts1[2][0..4].try_into().unwrap()), DIAG_CNTL_CMD_BUFFERING_TX_MODE);
        assert_eq!(pkts1[2][12], 2);

        let (id2, pkts2) = sess.build_diag_id_activation_pkts("msm/modem/oem_pd", 3, 3);
        assert_eq!(id2, 3);
        assert_eq!(pkts2.len(), 3);
        assert_eq!(u32::from_le_bytes(pkts2[1][0..4].try_into().unwrap()), DIAG_CNTL_CMD_DIAG_MODE);
        assert_eq!(*pkts2[1].last().unwrap(), 3);
        assert_eq!(u32::from_le_bytes(pkts2[2][0..4].try_into().unwrap()), DIAG_CNTL_CMD_BUFFERING_TX_MODE);
        assert_eq!(pkts2[2][12], 3);

        assert_eq!(sess.pd_list_summary(), "2:root_pd,3:oem_pd");
    }

    #[test]
    fn extracts_log_id_and_body_for_0x10_and_0x9e_headers() {
        let body = [0x11u8, 0x22, 0x33, 0x44, 0x55];
        let p10 = wrap_diag_log(0xB800, &body);
        assert_eq!(
            extract_diag_log_id_and_body(&p10),
            Some((0xB800, body.as_slice()))
        );

        let mut p9e = wrap_enhd_log(0xB97F, &body);
        p9e.extend_from_slice(&[0xaa, 0xbb, 0xcc]); // trailing bytes beyond item_len must be excluded
        assert_eq!(
            extract_diag_log_id_and_body(&p9e),
            Some((0xB97F, body.as_slice()))
        );

        // Also wrapped in 0x98 multi-radio header.
        let mut ext = vec![DIAG_MULTI_RADIO_CMD_F, 0, 0, 0, 1, 0, 0, 0];
        ext.extend_from_slice(&wrap_enhd_log(0xB0E2, &body));
        assert_eq!(
            extract_diag_log_id_and_body(&ext),
            Some((0xB0E2, body.as_slice()))
        );

        // Truncated 0x9E (<24B) and non-log cmd are rejected.
        assert_eq!(extract_diag_log_id_and_body(&p9e[..23]), None);
        assert_eq!(extract_diag_log_id_and_body(&[0x13, 0, 0, 0]), None);
    }

    #[test]
    fn decodes_0x9e_wrapped_b97f_and_b800_and_prioritizes_sample_hex() {
        // 5GSM 0xC2 body for 0xB800.
        let rule = [0x01, 0x00, 0x03, 0x30, 0xff, 0x01];
        let ambr = [0x06, 0x06, 0x01, 0xf4, 0x06, 0x00, 0x64];
        let qfd = [0x79, 0x00, 0x06, 0x01, 0x20, 0x41, 0x01, 0x01, 0x09];
        let mut nas = vec![EPD_5GSM, 0x01, 0x01, MSG_5GSM_PDU_SESSION_EST_ACCEPT, 0x11, 0x00, rule.len() as u8];
        nas.extend_from_slice(&rule);
        nas.extend_from_slice(&ambr);
        nas.extend_from_slice(&qfd);
        let mut b800_body = vec![1, 0, 0, 0, 15, 2, 0];
        b800_body.extend_from_slice(&nas);
        let p9e_b800 = wrap_enhd_log(LOG_NR_NAS_5GSM_PLAIN_IN, &b800_body);
        let cap = decode_diag_log_packet(&p9e_b800, 1_766_000_500).unwrap();
        assert_eq!(cap.log_id, LOG_NR_NAS_5GSM_PLAIN_IN);
        assert_eq!(cap.dl_ambr_bps, Some(500_000_000));

        // 0xB97F v3.0 body with 1 neighbor cell (pci=222).
        let rsrp_nbr = encode_q7_neg(-94.0);
        let rsrq_nbr = encode_q7_neg(-11.0);
        let mut ml1_body = vec![0x00, 0x00, 0x03, 0x00];
        ml1_body.extend_from_slice(&[0, 0, 0, 0, 1, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]);
        let mut car = vec![0u8; 40];
        car[0..4].copy_from_slice(&633_984u32.to_le_bytes());
        car[5] = 1;
        car[6..8].copy_from_slice(&100u16.to_le_bytes());
        ml1_body.extend_from_slice(&car);
        ml1_body.extend_from_slice(&222u16.to_le_bytes());
        ml1_body.extend_from_slice(&50u16.to_le_bytes());
        ml1_body.push(0);
        ml1_body.extend_from_slice(&[0u8; 3]);
        ml1_body.extend_from_slice(&rsrp_nbr.to_le_bytes());
        ml1_body.extend_from_slice(&rsrq_nbr.to_le_bytes());
        let p9e_b97f = wrap_enhd_log(LOG_NR_ML1_MEAS_DB_UPDATE, &ml1_body);

        // 0x13 bad-cmd frame arrives first, then 0x9E B800 and 0x9E B97F in one datagram.
        let mut datagram = non_hdlc_encode(&[0x13, 0x01, 0x02, 0x03]);
        datagram.extend_from_slice(&non_hdlc_encode(&p9e_b800));
        datagram.extend_from_slice(&non_hdlc_encode(&p9e_b97f));

        let state = Arc::new(Mutex::new(DiagState::default()));
        let mut hdlc = HdlcDecoder::default();
        apply_data_chunk(&datagram, &mut hdlc, &state);

        let st = state.lock().unwrap();
        assert_eq!(st.cmd_counts.get(&DIAG_LOG_ENHD_F), Some(&2));
        assert_eq!(st.log_id_counts.get(&LOG_NR_NAS_5GSM_PLAIN_IN), Some(&1));
        assert_eq!(st.log_id_counts.get(&LOG_NR_ML1_MEAS_DB_UPDATE), Some(&1));
        assert_eq!(st.nr_neighbors.len(), 1);
        assert_eq!(st.nr_neighbors[0].pci, 222);
        assert_eq!(st.last_capture.as_ref().unwrap().dl_ambr_bps, Some(500_000_000));
        // 0x9E sample takes priority over 0x13 and keeps the first 0x9E frame's 28B hex.
        assert_eq!(
            st.sample_hex.as_deref(),
            Some(format!("0x9e: {}", hex_preview(&p9e_b800, 28)).as_str())
        );
    }

    #[test]
    fn skips_encrypted_0x9e_bodies_and_records_0x9e_enc_count_and_sample() {
        let state = Arc::new(Mutex::new(DiagState::default()));
        let mut hdlc = HdlcDecoder::default();
        apply_data_chunk(&non_hdlc_encode(&[0x13, 0xaa, 0xbb]), &mut hdlc, &state);
        assert!(state.lock().unwrap().sample_hex.as_deref().unwrap().starts_with("0x13:"));

        // Encrypted-looking 0x9E wrapping 0xB800 (body won't match plaintext 5GSM EPD)
        // and another 0x9E with an unknown inner log_id.
        let enc_body = [0xde, 0xad, 0xbe, 0xef, 0x99, 0x88, 0x77, 0x66, 0x55, 0x44];
        let e1 = wrap_enhd_log(LOG_NR_NAS_5GSM_PLAIN_IN, &enc_body);
        let e2 = wrap_enhd_log(0x1d15, &enc_body); // RSA pubkey log id must still be counted
        let mut chunk = non_hdlc_encode(&e1);
        chunk.extend_from_slice(&non_hdlc_encode(&e2));
        apply_data_chunk(&chunk, &mut hdlc, &state);

        let st = state.lock().unwrap();
        assert_eq!(st.enhd_enc_count, 2);
        assert!(st.format_cmd_counts().contains("0x9e_enc:2"));
        assert_eq!(st.log_id_counts.get(&LOG_NR_NAS_5GSM_PLAIN_IN), Some(&1));
        assert_eq!(st.log_id_counts.get(&0x1d15), Some(&1));
        assert!(st.last_capture.is_none());
        assert!(st.nr_neighbors.is_empty());
        assert_eq!(
            st.sample_hex.as_deref(),
            Some(format!("0x9e: {}", hex_preview(&e1, 28)).as_str())
        );
    }
}
