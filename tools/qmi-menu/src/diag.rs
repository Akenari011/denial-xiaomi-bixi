//! Pure-Rust read-only Qualcomm RPMSG DIAG listener & 3GPP NAS (TS 24.501 / TS 24.301) decoder.
//!
//! Strictly read-only: only performs DIAG_CNTL handshake and enables log mask `0x0B` for
//! `0xB800/0xB801/0xB80A/0xB80B/0xB814` (NR5G 5GSM/5GMM) and `0xB0E2/0xB0E3` (LTE ESM).
//! Never writes NV, MBN, EFS, or modem configuration.

use std::collections::BTreeSet;
use std::ffi::CString;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::wds::format_bps;

// Linux RPMSG ioctl (include/uapi/linux/rpmsg.h).
pub const RPMSG_CREATE_EPT_IOCTL: u64 = 0x4028_b501;
pub const RPMSG_ADDR_ANY: u32 = 0xffff_ffff;
// RPMSG DIAG_CNTL listener constants/helpers are kept dormant for future safe integration.
// On SM8750, raw RPMSG DIAG_CNTL triggers MPSS glink_channel_migration.c:603 assert.
#[allow(dead_code)]
const RPMSG_SYSFS_DIR: &str = "/sys/bus/rpmsg/devices";
#[allow(dead_code)]
const RPMSG_CLASS_DIR: &str = "/sys/class/rpmsg";
#[allow(dead_code)]
const MPSS_RPROC_MATCH: &str = "4080000.remoteproc";
pub const DIAG_DISABLED_REASON: &str =
    "DIAG disabled on SM8750 (raw RPMSG DIAG_CNTL crashes MPSS glink_channel_migration)";

// DIAG framing & packet IDs (verified from linux-msm/diag & fgsect/scat).
pub const DIAG_LOG_F: u8 = 0x10;
pub const DIAG_LOG_CONFIG_F: u32 = 0x73;
pub const LOG_CONFIG_SET_MASK_OP: u32 = 3;
const NHDLC_FLAG: u8 = 0x7e;
const NHDLC_VERSION: u8 = 0x01;
const HDLC_ESC: u8 = 0x7d;
const HDLC_ESC_XOR: u8 = 0x20;

// DIAG_CNTL message IDs (verified from linux-msm/diag router/diag_cntl.c).
const DIAG_CNTL_CMD_DIAG_MODE: u32 = 3;
const DIAG_CNTL_CMD_FEATURE_MASK: u32 = 8;
const DIAG_CNTL_CMD_LOG_MASK: u32 = 9;
const DIAG_CNTL_CMD_BUFFERING_TX_MODE: u32 = 17;
#[allow(dead_code)]
const DIAG_CNTL_CMD_DIAG_ID: u32 = 33;
const DIAG_CTRL_MASK_VALID: u8 = 3;

// DIAG feature bits (verified from linux-msm/diag router/diag.h).
#[allow(dead_code)]
const DIAG_FEATURE_FEATURE_MASK_SUPPORT: u32 = 1 << 0;
#[allow(dead_code)]
const DIAG_FEATURE_DIAG_MASTER_SETS_COMMON_MASK: u32 = 1 << 1;
#[allow(dead_code)]
const DIAG_FEATURE_REQ_RSP_SUPPORT: u32 = 1 << 4;
#[allow(dead_code)]
const DIAG_FEATURE_APPS_HDLC_ENCODE: u32 = 1 << 6;
#[allow(dead_code)]
const DIAG_FEATURE_DIAG_ID: u32 = 1 << 15;
#[allow(dead_code)]
const DIAG_FEATURE_DIAG_ID_FEATURE_MASK: u32 = 1 << 19;

// Equipment 0x0B log IDs (verified from fgsect/scat).
pub const LOG_EQUIP_ID_NAS: u8 = 0x0b;
pub const LOG_LTE_NAS_ESM_PLAIN_IN: u16 = 0xb0e2;
pub const LOG_LTE_NAS_ESM_PLAIN_OUT: u16 = 0xb0e3;
pub const LOG_NR_NAS_5GSM_PLAIN_IN: u16 = 0xb800;
pub const LOG_NR_NAS_5GSM_PLAIN_OUT: u16 = 0xb801;
pub const LOG_NR_NAS_5GMM_PLAIN_IN: u16 = 0xb80a;
pub const LOG_NR_NAS_5GMM_PLAIN_OUT: u16 = 0xb80b;
pub const LOG_NR_NAS_5GMM_CONTAINER: u16 = 0xb814;
pub const NAS_LOG_LAST_ITEM: u32 = 0x0820;

const ENABLED_NAS_ITEMS: &[u16] = &[
    LOG_LTE_NAS_ESM_PLAIN_IN,
    LOG_LTE_NAS_ESM_PLAIN_OUT,
    LOG_NR_NAS_5GSM_PLAIN_IN,
    LOG_NR_NAS_5GSM_PLAIN_OUT,
    LOG_NR_NAS_5GMM_PLAIN_IN,
    LOG_NR_NAS_5GMM_PLAIN_OUT,
    LOG_NR_NAS_5GMM_CONTAINER,
];

// 3GPP TS 24.501 & TS 24.301 constants.
const EPD_5GSM: u8 = 0x2e;
const EPD_5GMM: u8 = 0x7e;
const MSG_5GMM_DL_NAS_TRANSPORT: u8 = 0x68;
const MSG_5GSM_PDU_SESSION_EST_ACCEPT: u8 = 0xc2;
const MSG_5GSM_PDU_SESSION_MOD_COMMAND: u8 = 0xc9;
const PD_EPS_SESSION_MGMT: u8 = 0x02;
const MSG_ESM_ACT_DEFAULT_BEARER_REQ: u8 = 0xc1;

#[repr(C)]
struct RpmsgEndpointInfo {
    name: [u8; 32],
    src: u32,
    dst: u32,
}

const _: () = assert!(std::mem::size_of::<RpmsgEndpointInfo>() == 40);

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

/// Live status of the read-only RPMSG DIAG listener.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct DiagState {
    pub connected: bool,
    pub permission_denied: bool,
    pub rpmsg_ctrl: Option<String>,
    pub status: String,
    pub packets_seen: u64,
    pub last_capture: Option<DiagCapture>,
}

/// Background non-blocking RPMSG DIAG listener handle.
pub struct DiagMonitor {
    stop: Arc<AtomicBool>,
    state: Arc<Mutex<DiagState>>,
    join: Option<JoinHandle<()>>,
}

impl DiagMonitor {
    /// Safe disabled handle: never scans/opens `/dev/rpmsg*` or calls `RPMSG_CREATE_EPT_IOCTL`.
    pub fn disabled() -> Self {
        Self {
            stop: Arc::new(AtomicBool::new(true)),
            state: Arc::new(Mutex::new(DiagState {
                connected: false,
                permission_denied: false,
                rpmsg_ctrl: None,
                status: DIAG_DISABLED_REASON.to_owned(),
                packets_seen: 0,
                last_capture: None,
            })),
            join: None,
        }
    }

    /// Disabled by default on SM8750: raw RPMSG `DIAG_CNTL` triggers MPSS fatal assert
    /// (`glink_channel_migration.c:603`) and stops the modem remote processor.
    pub fn start() -> Self {
        Self::disabled()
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

#[allow(dead_code)]
fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

#[allow(dead_code)]
fn update_state(state: &Arc<Mutex<DiagState>>, f: impl FnOnce(&mut DiagState)) {
    if let Ok(mut g) = state.lock() {
        f(&mut g);
    }
}

// ---------------------------------------------------------------------------
// HDLC CRC-16-CCITT & framing (verified from linux-msm/diag router/hdlc.c)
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
// Read-only DIAG_CNTL / LOG_CONFIG packet builders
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
    out.extend_from_slice(&10u32.to_le_bytes());
    out.extend_from_slice(&4u32.to_le_bytes());
    out.extend_from_slice(&mask.to_le_bytes());
    out.extend_from_slice(&[0u8, 0u8]);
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

/// Decode a raw (un-HDLC'd) `DIAG_LOG_F (0x10)` packet into a `DiagCapture` when relevant.
pub fn decode_diag_log_packet(pkt: &[u8], now_unix: u64) -> Option<DiagCapture> {
    if pkt.len() < 16 || pkt[0] != DIAG_LOG_F {
        return None;
    }
    let log_id = u16::from_le_bytes([pkt[6], pkt[7]]);
    let body = &pkt[16..];
    match log_id {
        LOG_NR_NAS_5GSM_PLAIN_IN | LOG_NR_NAS_5GSM_PLAIN_OUT => {
            if body.len() < 7 {
                return None;
            }
            decode_5gsm_nas(&body[7..], log_id, now_unix)
        }
        LOG_NR_NAS_5GMM_PLAIN_IN | LOG_NR_NAS_5GMM_PLAIN_OUT | LOG_NR_NAS_5GMM_CONTAINER => {
            if body.len() < 7 {
                return None;
            }
            let inner = unwrap_5gmm_to_5gsm(&body[7..])?;
            decode_5gsm_nas(inner, log_id, now_unix)
        }
        LOG_LTE_NAS_ESM_PLAIN_IN | LOG_LTE_NAS_ESM_PLAIN_OUT => {
            if body.len() < 4 {
                return None;
            }
            decode_lte_esm_nas(&body[4..], log_id, now_unix)
        }
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// RPMSG control device discovery & background listener
// ---------------------------------------------------------------------------

#[allow(dead_code)]
fn path_matches_mpss(path: &Path) -> bool {
    let target = fs::canonicalize(path).or_else(|_| fs::read_link(path));
    match target {
        Ok(p) => p.to_string_lossy().contains(MPSS_RPROC_MATCH),
        Err(_) => false,
    }
}

#[allow(dead_code)]
fn find_mpss_rpmsg_ctrl_in(
    sysfs_dir: &Path,
    class_dir: &Path,
    dev_dir: &Path,
) -> Option<(PathBuf, String)> {
    // 1) Preferred: /sys/bus/rpmsg/devices/*4080000.remoteproc*rpmsg_ctrl*/rpmsg/rpmsg_ctrlN
    if let Ok(entries) = fs::read_dir(sysfs_dir) {
        let mut devs: Vec<(bool, String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                if !name.contains(MPSS_RPROC_MATCH) || !name.contains("rpmsg_ctrl") {
                    return None;
                }
                let prefer = !name.contains("glink-edge.rpmsg_ctrl");
                Some((prefer, name, e.path()))
            })
            .collect();
        devs.sort_by(|a, b| (a.0, &a.1).cmp(&(b.0, &b.1)));
        for (_, sys_name, sys_path) in devs {
            if let Ok(sub_entries) = fs::read_dir(sys_path.join("rpmsg")) {
                let mut subs: Vec<String> = sub_entries
                    .flatten()
                    .map(|s| s.file_name().to_string_lossy().into_owned())
                    .filter(|s| s.starts_with("rpmsg_ctrl"))
                    .collect();
                subs.sort();
                for sub_name in subs {
                    let dev = dev_dir.join(&sub_name);
                    if dev.exists() {
                        return Some((dev, sys_name));
                    }
                }
            }
        }
    }
    // 2) Fallback: /sys/class/rpmsg/rpmsg_ctrl* symlink pointing into 4080000.remoteproc.
    if let Ok(entries) = fs::read_dir(class_dir) {
        let mut cls: Vec<(String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                name.starts_with("rpmsg_ctrl").then(|| (name, e.path()))
            })
            .collect();
        cls.sort_by(|a, b| a.0.cmp(&b.0));
        for (name, path) in cls {
            if path_matches_mpss(&path) {
                let dev = dev_dir.join(&name);
                if dev.exists() {
                    let label = fs::read_link(&path)
                        .map(|p| p.display().to_string())
                        .unwrap_or_else(|_| name.clone());
                    return Some((dev, label));
                }
            }
        }
    }
    None
}

#[allow(dead_code)]
fn find_mpss_rpmsg_ctrl() -> Option<(PathBuf, String)> {
    find_mpss_rpmsg_ctrl_in(
        Path::new(RPMSG_SYSFS_DIR),
        Path::new(RPMSG_CLASS_DIR),
        Path::new("/dev"),
    )
}

#[allow(dead_code)]
fn list_mpss_rpmsg_names() -> String {
    let mut names = BTreeSet::new();
    if let Ok(entries) = fs::read_dir(RPMSG_SYSFS_DIR) {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.contains(MPSS_RPROC_MATCH) {
                names.insert(name);
            }
        }
    }
    if let Ok(entries) = fs::read_dir(RPMSG_CLASS_DIR) {
        for entry in entries.flatten() {
            let dev_name = entry.file_name().to_string_lossy().into_owned();
            if dev_name.starts_with("rpmsg_ctrl") || !dev_name.starts_with("rpmsg") {
                continue;
            }
            if !path_matches_mpss(&entry.path()) {
                continue;
            }
            let label = fs::read_to_string(entry.path().join("name"))
                .ok()
                .map(|s| s.trim().to_owned())
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| "?".to_owned());
            names.insert(format!("{dev_name}:{label}"));
        }
    }
    let list: Vec<String> = names.into_iter().take(12).collect();
    if list.is_empty() {
        "none".to_owned()
    } else {
        list.join(",")
    }
}

#[allow(dead_code)]
fn list_rpmsg_data_devs() -> BTreeSet<String> {
    let mut set = BTreeSet::new();
    if let Ok(entries) = fs::read_dir("/dev") {
        for entry in entries.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if name.starts_with("rpmsg") && !name.starts_with("rpmsg_ctrl") {
                set.insert(name);
            }
        }
    }
    set
}

#[allow(dead_code)]
fn find_existing_rpmsg_ept_in(
    class_dir: &Path,
    sysfs_dir: &Path,
    dev_dir: &Path,
    ept_name: &str,
) -> Option<PathBuf> {
    // 1) Check /sys/class/rpmsg/rpmsgN/name (skip unreadable/nameless entries cleanly).
    if let Ok(entries) = fs::read_dir(class_dir) {
        let mut cls: Vec<(String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                if name.starts_with("rpmsg_ctrl") || !name.starts_with("rpmsg") {
                    return None;
                }
                Some((name, e.path()))
            })
            .collect();
        cls.sort_by(|a, b| a.0.cmp(&b.0));
        for (name, path) in cls {
            let Ok(ept_label) = fs::read_to_string(path.join("name")) else {
                continue;
            };
            if ept_label.trim() == ept_name && path_matches_mpss(&path) {
                let dev = dev_dir.join(&name);
                if dev.exists() {
                    return Some(dev);
                }
            }
        }
    }
    // 2) Check /sys/bus/rpmsg/devices/*4080000.remoteproc*.<ept_name>.*/rpmsg/rpmsgN.
    if let Ok(entries) = fs::read_dir(sysfs_dir) {
        let needle = format!(".{ept_name}.");
        let mut devs: Vec<(String, PathBuf)> = entries
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_string_lossy().into_owned();
                if name.contains(MPSS_RPROC_MATCH) && name.contains(&needle) {
                    Some((name, e.path()))
                } else {
                    None
                }
            })
            .collect();
        devs.sort_by(|a, b| a.0.cmp(&b.0));
        for (_, path) in devs {
            if let Ok(sub_entries) = fs::read_dir(path.join("rpmsg")) {
                for sub in sub_entries.flatten() {
                    let sub_name = sub.file_name().to_string_lossy().into_owned();
                    if sub_name.starts_with("rpmsg") && !sub_name.starts_with("rpmsg_ctrl") {
                        let dev = dev_dir.join(&sub_name);
                        if dev.exists() {
                            return Some(dev);
                        }
                    }
                }
            }
        }
    }
    None
}

#[allow(dead_code)]
fn find_existing_rpmsg_ept(ept_name: &str) -> Option<PathBuf> {
    find_existing_rpmsg_ept_in(
        Path::new(RPMSG_CLASS_DIR),
        Path::new(RPMSG_SYSFS_DIR),
        Path::new("/dev"),
        ept_name,
    )
}

#[allow(dead_code)]
fn open_rpmsg_ept(ctrl_fd: &File, ctrl_label: &str, ept_name: &str) -> io::Result<File> {
    if let Some(existing) = find_existing_rpmsg_ept(ept_name) {
        return OpenOptions::new()
            .read(true)
            .write(true)
            .custom_flags(libc::O_NONBLOCK | libc::O_CLOEXEC)
            .open(&existing)
            .map_err(|e| {
                io::Error::new(
                    e.kind(),
                    format!("open existing {} ({ept_name}): {e}", existing.display()),
                )
            });
    }

    let before = list_rpmsg_data_devs();
    let mut info = RpmsgEndpointInfo {
        name: [0u8; 32],
        src: RPMSG_ADDR_ANY,
        dst: RPMSG_ADDR_ANY,
    };
    let bytes = ept_name.as_bytes();
    let copy_len = bytes.len().min(31);
    info.name[..copy_len].copy_from_slice(&bytes[..copy_len]);

    let ret = unsafe { libc::ioctl(ctrl_fd.as_raw_fd(), RPMSG_CREATE_EPT_IOCTL as _, &info) };
    if ret < 0 {
        let e = io::Error::last_os_error();
        return Err(io::Error::new(
            e.kind(),
            format!("ioctl({RPMSG_CREATE_EPT_IOCTL:#x}) on {ctrl_label} ({ept_name}): {e}"),
        ));
    }

    let deadline = Instant::now() + Duration::from_millis(500);
    while Instant::now() < deadline {
        if let Some(p) = find_existing_rpmsg_ept(ept_name) {
            return OpenOptions::new()
                .read(true)
                .write(true)
                .custom_flags(libc::O_NONBLOCK | libc::O_CLOEXEC)
                .open(&p)
                .map_err(|e| {
                    io::Error::new(
                        e.kind(),
                        format!(
                            "open {} ({ept_name}) failed (glink create_ept returned NULL?): {e}",
                            p.display()
                        ),
                    )
                });
        }
        let after = list_rpmsg_data_devs();
        if let Some(new_name) = after.difference(&before).next() {
            let dev = Path::new("/dev").join(new_name);
            let label_ok = fs::read_to_string(Path::new(RPMSG_CLASS_DIR).join(new_name).join("name"))
                .ok()
                .map(|s| s.trim() == ept_name)
                .unwrap_or(false);
            if label_ok {
                return OpenOptions::new()
                    .read(true)
                    .write(true)
                    .custom_flags(libc::O_NONBLOCK | libc::O_CLOEXEC)
                    .open(&dev)
                    .map_err(|e| {
                        io::Error::new(
                            e.kind(),
                            format!(
                                "open {} ({ept_name}) failed (glink create_ept returned NULL?): {e}",
                                dev.display()
                            ),
                        )
                    });
            }
        }
        thread::sleep(Duration::from_millis(25));
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        format!("RPMSG endpoint {ept_name} did not appear"),
    ))
}

#[allow(dead_code)]
fn handle_cntl_bytes(
    buf: &[u8],
    cntl_file: &mut File,
    cmd_file: Option<&mut File>,
    data_file: &mut File,
    diag_id: &mut u8,
    features: &mut u32,
    masks_sent: &mut bool,
) {
    let mut off = 0usize;
    while off + 8 <= buf.len() {
        let cmd = u32::from_le_bytes(buf[off..off + 4].try_into().unwrap());
        let len = u32::from_le_bytes(buf[off + 4..off + 8].try_into().unwrap()) as usize;
        if off + 8 + len > buf.len() {
            break;
        }
        let body = &buf[off + 8..off + 8 + len];
        match cmd {
            DIAG_CNTL_CMD_FEATURE_MASK if body.len() >= 8 => {
                let modem_mask = u32::from_le_bytes(body[4..8].try_into().unwrap());
                let mut local = DIAG_FEATURE_FEATURE_MASK_SUPPORT
                    | DIAG_FEATURE_DIAG_MASTER_SETS_COMMON_MASK
                    | DIAG_FEATURE_APPS_HDLC_ENCODE
                    | DIAG_FEATURE_DIAG_ID
                    | DIAG_FEATURE_DIAG_ID_FEATURE_MASK;
                if cmd_file.is_some() {
                    local |= DIAG_FEATURE_REQ_RSP_SUPPORT;
                }
                *features = modem_mask & local;
                let _ = cntl_file.write_all(&build_cntl_feature_mask_pkt(*features));
                send_read_only_masks(cntl_file, cmd_file.as_deref(), data_file, *diag_id, *features);
                *masks_sent = true;
            }
            DIAG_CNTL_CMD_DIAG_ID if body.len() >= 8 => {
                let version = u32::from_le_bytes(body[0..4].try_into().unwrap());
                let incoming_id = u32::from_le_bytes(body[4..8].try_into().unwrap());
                let name_off = if (*features & DIAG_FEATURE_DIAG_ID_FEATURE_MASK) != 0 && version >= 2 {
                    if body.len() >= 12 {
                        let flen = u32::from_le_bytes(body[8..12].try_into().unwrap()) as usize;
                        12usize.saturating_add(flen)
                    } else {
                        body.len()
                    }
                } else {
                    8
                };
                if name_off < body.len() {
                    let raw_name = &body[name_off..];
                    let nul_end = raw_name.iter().position(|&b| b == 0).unwrap_or(raw_name.len());
                    let proc_name = &raw_name[..nul_end];
                    let assigned = if version >= 3 && incoming_id != 0 {
                        incoming_id as u8
                    } else {
                        2
                    };
                    *diag_id = assigned;
                    if let Ok(c_name) = CString::new(proc_name) {
                        let nb = c_name.as_bytes_with_nul();
                        let hdr_len = (8 + nb.len()) as u32;
                        let mut resp = Vec::with_capacity(8 + hdr_len as usize);
                        resp.extend_from_slice(&DIAG_CNTL_CMD_DIAG_ID.to_le_bytes());
                        resp.extend_from_slice(&hdr_len.to_le_bytes());
                        resp.extend_from_slice(&1u32.to_le_bytes()); // version=1
                        resp.extend_from_slice(&u32::from(assigned).to_le_bytes());
                        resp.extend_from_slice(nb);
                        let _ = cntl_file.write_all(&resp);
                    }
                }
            }
            _ => {}
        }
        off += 8 + len;
    }
}

#[allow(dead_code)]
fn send_read_only_masks(
    cntl_file: &mut File,
    cmd_file: Option<&File>,
    data_file: &mut File,
    diag_id: u8,
    features: u32,
) {
    let _ = cntl_file.write_all(&build_cntl_log_mask_pkt());
    let _ = cntl_file.write_all(&build_cntl_diag_mode_pkt(diag_id));
    let _ = cntl_file.write_all(&build_cntl_buffering_streaming_pkt(diag_id));
    let set_mask_cmd = build_log_config_set_mask_cmd();
    if let Some(mut cf) = cmd_file {
        let _ = cf.write_all(&non_hdlc_encode(&set_mask_cmd));
    } else if (features & DIAG_FEATURE_APPS_HDLC_ENCODE) != 0 {
        let _ = data_file.write_all(&set_mask_cmd);
    } else {
        let _ = data_file.write_all(&hdlc_encode(&set_mask_cmd));
    }
}

#[allow(dead_code)]
fn run_diag_loop(stop: Arc<AtomicBool>, state: Arc<Mutex<DiagState>>) {
    let Some((ctrl_path, ctrl_sys_name)) = find_mpss_rpmsg_ctrl() else {
        update_state(&state, |s| {
            s.status = format!("MPSS RPMSG control device ({MPSS_RPROC_MATCH}) not found");
        });
        return;
    };
    let ctrl_str = ctrl_path.display().to_string();
    let ctrl_label = format!("{ctrl_str} [{ctrl_sys_name}]");
    update_state(&state, |s| {
        s.rpmsg_ctrl = Some(ctrl_label.clone());
    });

    let ctrl_file = match OpenOptions::new().read(true).write(true).open(&ctrl_path) {
        Ok(f) => f,
        Err(e) => {
            let denied = matches!(e.kind(), io::ErrorKind::PermissionDenied);
            update_state(&state, |s| {
                s.permission_denied = denied;
                s.status = if denied {
                    format!("Permission denied for {ctrl_label} (run as root for live AMBR/5QI)")
                } else {
                    format!("Failed to open {ctrl_label}: {e}")
                };
            });
            return;
        }
    };

    let mut cntl_file = match open_rpmsg_ept(&ctrl_file, &ctrl_label, "DIAG_CNTL") {
        Ok(f) => f,
        Err(e) => {
            let denied = matches!(e.kind(), io::ErrorKind::PermissionDenied);
            let avail = list_mpss_rpmsg_names();
            update_state(&state, |s| {
                s.permission_denied = denied;
                s.status = format!("Failed DIAG_CNTL on {ctrl_label}: {e} | mpss_rpmsg=[{avail}]");
            });
            return;
        }
    };
    let mut data_file = match open_rpmsg_ept(&ctrl_file, &ctrl_label, "DIAG")
        .or_else(|_| open_rpmsg_ept(&ctrl_file, &ctrl_label, "DIAG_DATA"))
    {
        Ok(f) => f,
        Err(e) => {
            update_state(&state, |s| {
                s.status = format!("Failed DIAG data on {ctrl_label}: {e}");
            });
            return;
        }
    };
    let mut cmd_file = open_rpmsg_ept(&ctrl_file, &ctrl_label, "DIAG_CMD").ok();

    let mut diag_id = 0u8;
    let mut features = 0u32;
    let mut masks_sent = false;
    let mut hdlc = HdlcDecoder::default();
    let mut buf = vec![0u8; 16384];

    // Kick off read-only NAS log mask immediately in case modem skips feature negotiation.
    send_read_only_masks(&mut cntl_file, cmd_file.as_ref(), &mut data_file, diag_id, features);
    let started_at = Instant::now();
    update_state(&state, |s| {
        s.connected = true;
        s.status = format!("Listening read-only on {ctrl_str} (0xB800/0xB80A/0xB0E2)");
    });

    while !stop.load(Ordering::Relaxed) {
        let mut pfds = [
            libc::pollfd {
                fd: cntl_file.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: data_file.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        let n = unsafe { libc::poll(pfds.as_mut_ptr(), pfds.len() as libc::nfds_t, 250) };
        if n < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            update_state(&state, |s| {
                s.connected = false;
                s.status = format!("DIAG poll error: {err}");
            });
            break;
        }

        if (pfds[0].revents & libc::POLLIN) != 0 {
            loop {
                match cntl_file.read(&mut buf) {
                    Ok(0) => break,
                    Ok(len) => handle_cntl_bytes(
                        &buf[..len],
                        &mut cntl_file,
                        cmd_file.as_mut(),
                        &mut data_file,
                        &mut diag_id,
                        &mut features,
                        &mut masks_sent,
                    ),
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                    Err(_) => break,
                }
            }
        }
        if !masks_sent && started_at.elapsed() > Duration::from_secs(2) {
            send_read_only_masks(&mut cntl_file, cmd_file.as_ref(), &mut data_file, diag_id, features);
            masks_sent = true;
        }

        if (pfds[1].revents & libc::POLLIN) != 0 {
            loop {
                match data_file.read(&mut buf) {
                    Ok(0) => break,
                    Ok(len) => {
                        let chunk = &buf[..len];
                        let now = unix_now();
                        let mut parsed = Vec::new();
                        if (features & DIAG_FEATURE_APPS_HDLC_ENCODE) != 0 {
                            if let Some(cap) = decode_diag_log_packet(chunk, now) {
                                parsed.push(cap);
                            }
                        } else {
                            for frame in hdlc.push(chunk) {
                                if let Some(cap) = decode_diag_log_packet(&frame, now) {
                                    parsed.push(cap);
                                }
                            }
                            if parsed.is_empty() && chunk.first() == Some(&DIAG_LOG_F) {
                                if let Some(cap) = decode_diag_log_packet(chunk, now) {
                                    parsed.push(cap);
                                }
                            }
                        }
                        update_state(&state, |s| {
                            s.packets_seen = s.packets_seen.saturating_add(1);
                            if let Some(last) = parsed.into_iter().last() {
                                s.status = format!("Captured {}", last.source);
                                s.last_capture = Some(last);
                            }
                        });
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                    Err(_) => break,
                }
            }
        }
    }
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

        let mask_cmd = build_log_config_set_mask_cmd();
        assert_eq!(u32::from_le_bytes(mask_cmd[0..4].try_into().unwrap()), 0x73);
        assert_eq!(u32::from_le_bytes(mask_cmd[4..8].try_into().unwrap()), 3);
        assert_eq!(u32::from_le_bytes(mask_cmd[8..12].try_into().unwrap()), 0x0b);
        let mask = &mask_cmd[16..];
        assert_ne!(mask[0x00e2 / 8] & (1 << (0x00e2 % 8)), 0);
        assert_ne!(mask[0x0800 / 8] & (1 << (0x0800 % 8)), 0);
    }

    #[test]
    fn decodes_5gsm_c2_pdu_session_accept_with_ambr_5qi_qfi() {
        // QoS rule #1: DQR=1, op=create(1), num_pf=0, precedence=255, QFI=1.
        let rule = [0x01, 0x00, 0x03, 0x30, 0xff, 0x01];
        // Session-AMBR: DL = 500 Mbps (unit 0x06, 0x01f4), UL = 100 Mbps (unit 0x06, 0x0064).
        let ambr = [0x06, 0x06, 0x01, 0xf4, 0x06, 0x00, 0x64];
        // Optional IE 0x79 (Authorized QoS flow descriptions): QFI=1, create(0x20), E=1|1 param, 5QI(0x01, len=1, val=9).
        let qfd = [0x79, 0x00, 0x06, 0x01, 0x20, 0x41, 0x01, 0x01, 0x09];
        // Optional IE 0x25 (DNN): "3gnet".
        let dnn = [0x25, 0x06, 0x05, b'3', b'g', b'n', b'e', b't'];

        let mut nas = vec![
            EPD_5GSM, 0x01, 0x01, MSG_5GSM_PDU_SESSION_EST_ACCEPT, 0x11,
            0x00, rule.len() as u8,
        ];
        nas.extend_from_slice(&rule);
        nas.extend_from_slice(&ambr);
        nas.extend_from_slice(&qfd);
        nas.extend_from_slice(&dnn);

        let mut body = vec![1, 0, 0, 0, 15, 2, 0]; // version=1, rel 15.2.0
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

        // Also verify 5GMM DL NAS Transport (0x68) unwrap inside 0xB80A.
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
        // 5GSM 0xC9 with IEI 0x2A Session-AMBR (1 Gbps / 200 Mbps).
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

        // LTE ESM 0xC1: EBI=5, PD=0x02, PTI=1, EPS QoS=[len=1, QCI=9], APN="3gnet", PDN=[len=5, v4],
        // APN-AMBR IEI=0x5E: base DL=0xfe (8640), base UL=0xfe, ext DL=0xfa (256 Mbps), ext UL=0x90 (86 Mbps),
        // ext2 DL=1 (+256 Mbps => 512 Mbps), ext2 UL=0 (86 Mbps).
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
        assert!(!st.connected);
        assert!(!st.permission_denied);
        assert!(st.rpmsg_ctrl.is_none());
        assert!(st.last_capture.is_none());
        assert_eq!(st.status, DIAG_DISABLED_REASON);
    }

    #[test]
    fn discovers_mpss_rpmsg_ctrl_and_skips_nameless_epts() {
        use std::os::unix::fs::symlink;
        assert_eq!(std::mem::size_of::<RpmsgEndpointInfo>(), 40);
        assert_eq!(RPMSG_CREATE_EPT_IOCTL, (1u64 << 30) | (40u64 << 16) | (0xb5u64 << 8) | 0x01);

        let root = std::env::temp_dir().join(format!("bixi-rpmsg-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        let sysfs = root.join("sys_bus");
        let class = root.join("sys_class");
        let dev = root.join("dev");
        fs::create_dir_all(&sysfs).unwrap();
        fs::create_dir_all(&class).unwrap();
        fs::create_dir_all(&dev).unwrap();

        // Simulate ADSP (ctrl2), CDSP (ctrl1), and MPSS (ctrl0) under /sys/bus/rpmsg/devices.
        let adsp = sysfs.join("6800000.remoteproc:glink-edge.rpmsg_ctrl.0.0/rpmsg/rpmsg_ctrl2");
        let cdsp = sysfs.join("32300000.remoteproc:glink-edge.rpmsg_ctrl.0.0/rpmsg/rpmsg_ctrl1");
        let mpss = sysfs.join("4080000.remoteproc:glink-edge.rpmsg_ctrl.0.0/rpmsg/rpmsg_ctrl0");
        fs::create_dir_all(&adsp).unwrap();
        fs::create_dir_all(&cdsp).unwrap();
        fs::create_dir_all(&mpss).unwrap();
        fs::write(dev.join("rpmsg_ctrl0"), b"").unwrap();
        fs::write(dev.join("rpmsg_ctrl1"), b"").unwrap();
        fs::write(dev.join("rpmsg_ctrl2"), b"").unwrap();

        let (picked, label) = find_mpss_rpmsg_ctrl_in(&sysfs, &class, &dev).unwrap();
        assert_eq!(picked, dev.join("rpmsg_ctrl0"));
        assert!(label.contains("4080000.remoteproc:glink-edge.rpmsg_ctrl.0.0"));

        // Simulate /sys/class/rpmsg: rpmsg0 has NO name file (old `.ok()?` bug aborted here!),
        // rpmsg1 is ADSP DIAG_CNTL (must be ignored), rpmsg2 is MPSS DIAG_CNTL (must be matched).
        let target_adsp = root.join("devices/platform/soc@0/6800000.remoteproc/rpmsg1");
        let target_mpss = root.join("devices/platform/soc@0/4080000.remoteproc/rpmsg2");
        let target_empty = root.join("devices/platform/soc@0/4080000.remoteproc/rpmsg0");
        fs::create_dir_all(&target_adsp).unwrap();
        fs::create_dir_all(&target_mpss).unwrap();
        fs::create_dir_all(&target_empty).unwrap();
        fs::write(target_adsp.join("name"), b"DIAG_CNTL\n").unwrap();
        fs::write(target_mpss.join("name"), b"DIAG_CNTL\n").unwrap();
        symlink(&target_empty, class.join("rpmsg0")).unwrap();
        symlink(&target_adsp, class.join("rpmsg1")).unwrap();
        symlink(&target_mpss, class.join("rpmsg2")).unwrap();
        fs::write(dev.join("rpmsg0"), b"").unwrap();
        fs::write(dev.join("rpmsg1"), b"").unwrap();
        fs::write(dev.join("rpmsg2"), b"").unwrap();

        let ept = find_existing_rpmsg_ept_in(&class, &sysfs, &dev, "DIAG_CNTL").unwrap();
        assert_eq!(ept, dev.join("rpmsg2"));

        let _ = fs::remove_dir_all(&root);
    }
}
