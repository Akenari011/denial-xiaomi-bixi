//! QMI framing over QRTR: 7-byte header (`kind u8, txn u16, msg_id u16, len u16`)
//! followed by TLVs (`tag u8, len u16, value[len]`). No QMUX framing is used on QRTR.

use std::cell::Cell;
use std::fmt;
use std::io;
use std::time::{Duration, Instant};

use crate::qrtr::{Addr, Socket};

/// Well-known QMI service IDs.
pub mod service {
    pub const CTL: u32 = 0x00;
    pub const WDS: u32 = 0x01;
    pub const DMS: u32 = 0x02;
    pub const NAS: u32 = 0x03;
    pub const QOS: u32 = 0x04;
    pub const WMS: u32 = 0x05;
    pub const VOICE: u32 = 0x09;
    pub const UIM: u32 = 0x0b;
    pub const LOC: u32 = 0x10;
    pub const IMS: u32 = 0x12;
    pub const WDA: u32 = 0x1a;
    pub const PDC: u32 = 0x24;
    pub const DPM: u32 = 0x2f;

    pub fn name(id: u32) -> &'static str {
        match id {
            CTL => "CTL",
            WDS => "WDS",
            DMS => "DMS",
            NAS => "NAS",
            QOS => "QOS",
            WMS => "WMS",
            VOICE => "VOICE",
            UIM => "UIM",
            LOC => "LOC",
            IMS => "IMS",
            WDA => "WDA",
            PDC => "PDC",
            DPM => "DPM",
            _ => "UNKNOWN",
        }
    }
}

/// Mandatory result TLV in QMI responses.
pub const TLV_RESULT: u8 = 0x02;

pub const ERR_NONE: u16 = 0x0000;
pub const ERR_MALFORMED_MSG: u16 = 0x0001;
pub const ERR_NO_MEMORY: u16 = 0x0002;
pub const ERR_INTERNAL: u16 = 0x0003;
pub const ERR_ABORTED: u16 = 0x0004;
pub const ERR_CLIENT_IDS_EXHAUSTED: u16 = 0x0005;
pub const ERR_INVALID_CLIENT_ID: u16 = 0x0007;
pub const ERR_INVALID_PROFILE: u16 = 0x000a;
pub const ERR_NO_NETWORK_FOUND: u16 = 0x000d;
pub const ERR_CALL_FAILED: u16 = 0x000e;
pub const ERR_OUT_OF_CALL: u16 = 0x000f;
pub const ERR_NOT_PROVISIONED: u16 = 0x0010;
pub const ERR_MISSING_ARG: u16 = 0x0011;
pub const ERR_DEVICE_IN_USE: u16 = 0x0017;
pub const ERR_NETWORK_UNSUPPORTED: u16 = 0x0018;
pub const ERR_DEVICE_UNSUPPORTED: u16 = 0x0019;
pub const ERR_NO_EFFECT: u16 = 0x001a;
pub const ERR_INVALID_PROFILE_TYPE: u16 = 0x001e;
pub const ERR_UIM_UNINITIALIZED: u16 = 0x0025;
pub const ERR_INTERFACE_NOT_FOUND: u16 = 0x002b;
pub const ERR_INVALID_DATA_FORMAT: u16 = 0x002d;
pub const ERR_INVALID_ARG: u16 = 0x0030;
pub const ERR_INVALID_INDEX: u16 = 0x0031;
pub const ERR_NO_ENTRY: u16 = 0x0032;
pub const ERR_DEVICE_NOT_READY: u16 = 0x0034;
pub const ERR_NETWORK_NOT_READY: u16 = 0x0035;
pub const ERR_INVALID_TRANSITION: u16 = 0x003c;
pub const ERR_SESSION_INACTIVE: u16 = 0x0041;
pub const ERR_SESSION_INVALID: u16 = 0x0042;
pub const ERR_SESSION_OWNERSHIP: u16 = 0x0043;
pub const ERR_INVALID_OPERATION: u16 = 0x0046;
pub const ERR_INVALID_QMI_COMMAND: u16 = 0x0047;
pub const ERR_INFO_UNAVAILABLE: u16 = 0x004a;
pub const ERR_OPERATION_PARTIAL_FAILURE: u16 = 0x004e;
pub const ERR_POLICY_MISMATCH: u16 = 0x004f;
pub const ERR_EXTENDED_INTERNAL: u16 = 0x0051;
pub const ERR_ACCESS_DENIED: u16 = 0x0052;
pub const ERR_HARDWARE_RESTRICTED: u16 = 0x0053;
pub const ERR_INCOMPATIBLE_STATE: u16 = 0x005a;
pub const ERR_NO_RADIO: u16 = 0x005d;
pub const ERR_NOT_SUPPORTED: u16 = 0x005e;
pub const ERR_NO_SUBSCRIPTION: u16 = 0x005f;
pub const ERR_NO_SIM: u16 = 0x0066;
pub const ERR_NO_PERMISSION: u16 = 0x0073;
pub const ERR_TOO_SOON: u16 = 0x0074;
pub const ERR_OPERATION_IN_PROGRESS: u16 = 0x0076;

pub fn error_name(code: u16) -> &'static str {
    match code {
        ERR_NONE => "None",
        ERR_MALFORMED_MSG => "MalformedMessage",
        ERR_NO_MEMORY => "NoMemory",
        ERR_INTERNAL => "Internal",
        ERR_ABORTED => "Aborted",
        ERR_CLIENT_IDS_EXHAUSTED => "ClientIdsExhausted",
        ERR_INVALID_CLIENT_ID => "InvalidClientId",
        ERR_INVALID_PROFILE => "InvalidProfile",
        ERR_NO_NETWORK_FOUND => "NoNetworkFound",
        ERR_CALL_FAILED => "CallFailed",
        ERR_OUT_OF_CALL => "OutOfCall",
        ERR_NOT_PROVISIONED => "NotProvisioned",
        ERR_MISSING_ARG => "MissingArgument",
        ERR_DEVICE_IN_USE => "DeviceInUse",
        ERR_NETWORK_UNSUPPORTED => "NetworkUnsupported",
        ERR_DEVICE_UNSUPPORTED => "DeviceUnsupported",
        ERR_NO_EFFECT => "NoEffect",
        ERR_INVALID_PROFILE_TYPE => "InvalidProfileType",
        ERR_UIM_UNINITIALIZED => "UimUninitialized",
        ERR_INTERFACE_NOT_FOUND => "InterfaceNotFound",
        ERR_INVALID_DATA_FORMAT => "InvalidDataFormat",
        ERR_INVALID_ARG => "InvalidArgument",
        ERR_INVALID_INDEX => "InvalidIndex",
        ERR_NO_ENTRY => "NoEntry",
        ERR_DEVICE_NOT_READY => "DeviceNotReady",
        ERR_NETWORK_NOT_READY => "NetworkNotReady",
        ERR_INVALID_TRANSITION => "InvalidTransition",
        ERR_SESSION_INACTIVE => "SessionInactive",
        ERR_SESSION_INVALID => "SessionInvalid",
        ERR_SESSION_OWNERSHIP => "SessionOwnership",
        ERR_INVALID_OPERATION => "InvalidOperation",
        ERR_INVALID_QMI_COMMAND => "InvalidQmiCommand",
        ERR_INFO_UNAVAILABLE => "InformationUnavailable",
        ERR_OPERATION_PARTIAL_FAILURE => "OperationPartialFailure",
        ERR_POLICY_MISMATCH => "PolicyMismatch",
        ERR_EXTENDED_INTERNAL => "ExtendedInternal",
        ERR_ACCESS_DENIED => "AccessDenied",
        ERR_HARDWARE_RESTRICTED => "HardwareRestricted",
        ERR_INCOMPATIBLE_STATE => "IncompatibleState",
        ERR_NO_RADIO => "NoRadio",
        ERR_NOT_SUPPORTED => "NotSupported",
        ERR_NO_SUBSCRIPTION => "NoSubscription",
        ERR_NO_SIM => "NoSim",
        ERR_NO_PERMISSION => "NoPermission",
        ERR_TOO_SOON => "TooSoon",
        ERR_OPERATION_IN_PROGRESS => "OperationInProgress",
        _ => "UnknownError",
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Request,
    Response,
    Indication,
}

impl Kind {
    pub fn byte(self) -> u8 {
        match self {
            Kind::Request => 0x00,
            Kind::Response => 0x02,
            Kind::Indication => 0x04,
        }
    }

    pub fn from_byte(b: u8) -> Option<Self> {
        match b {
            0x00 => Some(Kind::Request),
            0x02 => Some(Kind::Response),
            0x04 => Some(Kind::Indication),
            _ => None,
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Kind::Request => "Request",
            Kind::Response => "Response",
            Kind::Indication => "Indication",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Message {
    pub kind: Kind,
    pub txn: u16,
    pub id: u16,
    tlvs: Vec<(u8, Vec<u8>)>,
}

impl Message {
    pub fn request(id: u16) -> Self {
        Self {
            kind: Kind::Request,
            txn: 0,
            id,
            tlvs: Vec::new(),
        }
    }

    pub fn response(txn: u16, id: u16) -> Self {
        Self {
            kind: Kind::Response,
            txn,
            id,
            tlvs: Vec::new(),
        }
    }

    pub fn indication(txn: u16, id: u16) -> Self {
        Self {
            kind: Kind::Indication,
            txn,
            id,
            tlvs: Vec::new(),
        }
    }

    pub fn with(mut self, tag: u8, value: impl Into<Vec<u8>>) -> Self {
        self.tlvs.push((tag, value.into()));
        self
    }

    pub fn with_ok_result(self) -> Self {
        self.with(TLV_RESULT, [0u8, 0, 0, 0])
    }

    pub fn with_err_result(self, err: u16) -> Self {
        let e = err.to_le_bytes();
        self.with(TLV_RESULT, [1u8, 0, e[0], e[1]])
    }

    pub fn tlv(&self, tag: u8) -> Option<&[u8]> {
        self.tlvs
            .iter()
            .find(|(k, _)| *k == tag)
            .map(|(_, v)| v.as_slice())
    }

    pub fn tlvs(&self) -> impl Iterator<Item = (u8, &[u8])> {
        self.tlvs.iter().map(|(k, v)| (*k, v.as_slice()))
    }

    /// Return `Ok(())` when result TLV `0x02` is SUCCESS, or the QMI error code.
    pub fn result(&self) -> Result<(), Error> {
        match self.tlv(TLV_RESULT) {
            Some(&[r0, r1, e0, e1]) => match u16::from_le_bytes([r0, r1]) {
                0 => Ok(()),
                _ => Err(Error::Qmi(u16::from_le_bytes([e0, e1]))),
            },
            _ => Err(Error::Malformed("missing result TLV 0x02")),
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        encode_message(self.kind, self.txn, self.id, &self.tlvs)
    }

    pub fn decode(buf: &[u8]) -> Result<Self, Error> {
        if buf.len() < 7 {
            return Err(Error::Malformed("short QMI header (< 7 bytes)"));
        }
        let kind = Kind::from_byte(buf[0]).ok_or(Error::Malformed("unknown QMI message type"))?;
        let le16 = |i: usize| u16::from_le_bytes([buf[i], buf[i + 1]]);
        let (txn, id, len) = (le16(1), le16(3), le16(5) as usize);
        if len != buf.len() - 7 {
            return Err(Error::Malformed("QMI payload length mismatch"));
        }
        let tlvs = decode_tlvs(&buf[7..])?;
        Ok(Self {
            kind,
            txn,
            id,
            tlvs,
        })
    }
}

pub fn encode_message(kind: Kind, txn: u16, id: u16, tlvs: &[(u8, Vec<u8>)]) -> Vec<u8> {
    let body: usize = tlvs.iter().map(|(_, v)| 3 + v.len()).sum();
    let mut out = Vec::with_capacity(7 + body);
    out.push(kind.byte());
    out.extend_from_slice(&txn.to_le_bytes());
    out.extend_from_slice(&id.to_le_bytes());
    out.extend_from_slice(&(body as u16).to_le_bytes());
    for (tag, val) in tlvs {
        out.push(*tag);
        out.extend_from_slice(&(val.len() as u16).to_le_bytes());
        out.extend_from_slice(val);
    }
    out
}

pub fn decode_tlvs(mut rest: &[u8]) -> Result<Vec<(u8, Vec<u8>)>, Error> {
    let mut tlvs = Vec::new();
    while !rest.is_empty() {
        if rest.len() < 3 {
            return Err(Error::Malformed("truncated TLV header"));
        }
        let tag = rest[0];
        let len = u16::from_le_bytes([rest[1], rest[2]]) as usize;
        if rest.len() < 3 + len {
            return Err(Error::Malformed("truncated TLV value"));
        }
        tlvs.push((tag, rest[3..3 + len].to_vec()));
        rest = &rest[3 + len..];
    }
    Ok(tlvs)
}

#[derive(Debug)]
pub enum Error {
    Io(io::Error),
    Qmi(u16),
    Timeout,
    ServiceNotFound(u32),
    Malformed(&'static str),
    InvalidInput(String),
    WithContext {
        context: String,
        source: Box<Error>,
    },
}

impl Error {
    pub fn with_context(self, context: impl Into<String>) -> Self {
        Error::WithContext {
            context: context.into(),
            source: Box::new(self),
        }
    }
}

impl fmt::Display for Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Error::Io(e) => write!(f, "IO error: {e}"),
            Error::Qmi(code) => write!(f, "QMI error {code:#06x} ({})", error_name(*code)),
            Error::Timeout => f.write_str("Timed out waiting for modem response"),
            Error::ServiceNotFound(id) => {
                write!(f, "QRTR service {id:#04x} ({}) not found", service::name(*id))
            }
            Error::Malformed(what) => write!(f, "Malformed QMI message: {what}"),
            Error::InvalidInput(msg) => write!(f, "Invalid input: {msg}"),
            Error::WithContext { context, source } => write!(f, "{source} [{context}]"),
        }
    }
}

impl std::error::Error for Error {}

impl Error {
    pub fn is_not_ready(&self) -> bool {
        matches!(
            self,
            Error::Qmi(ERR_INFO_UNAVAILABLE | ERR_DEVICE_NOT_READY | ERR_UIM_UNINITIALIZED)
        )
    }

    pub fn is_no_effect(&self) -> bool {
        match self {
            Error::Qmi(ERR_NO_EFFECT) => true,
            Error::WithContext { source, .. } => source.is_no_effect(),
            _ => false,
        }
    }

    /// True only when the QRTR transport/service itself failed (and cached clients should reconnect).
    pub fn is_transport_error(&self) -> bool {
        match self {
            Error::Io(_) | Error::Timeout | Error::ServiceNotFound(_) => true,
            Error::WithContext { source, .. } => source.is_transport_error(),
            _ => false,
        }
    }
}

impl From<io::Error> for Error {
    fn from(e: io::Error) -> Self {
        Error::Io(e)
    }
}

/// Synchronous QRTR client for one QMI service.
pub struct Client {
    sock: Socket,
    service_addr: Addr,
    service_id: u32,
    next_txn: Cell<u16>,
}

impl Client {
    pub fn connect(service_id: u32, lookup_timeout: Duration) -> Result<Self, Error> {
        let svc = crate::qrtr::find(service_id, lookup_timeout)?
            .ok_or(Error::ServiceNotFound(service_id))?;
        Ok(Self::new(service_id, svc.addr)?)
    }

    pub fn new(service_id: u32, service_addr: Addr) -> io::Result<Self> {
        Ok(Self {
            sock: Socket::new()?,
            service_addr,
            service_id,
            next_txn: Cell::new(1),
        })
    }

    pub fn service_id(&self) -> u32 {
        self.service_id
    }

    pub fn service_addr(&self) -> Addr {
        self.service_addr
    }

    fn alloc_txn(&self) -> u16 {
        let t = self.next_txn.get();
        self.next_txn.set(t.checked_add(1).unwrap_or(1));
        t
    }

    /// Send a request and return the matching response (even if TLV 0x02 signals an error).
    pub fn request(&self, mut msg: Message, timeout: Duration) -> Result<Message, Error> {
        let txn = self.alloc_txn();
        msg.kind = Kind::Request;
        msg.txn = txn;
        let id = msg.id;
        self.sock.send_to(&msg.encode(), self.service_addr)?;

        let deadline = Instant::now() + timeout;
        let mut buf = vec![0u8; 65536];
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(Error::Timeout);
            }
            let Some((n, from)) = self.sock.recv_from_timeout(&mut buf, remaining)? else {
                continue;
            };
            if from != self.service_addr {
                continue;
            }
            let Ok(reply) = Message::decode(&buf[..n]) else {
                continue;
            };
            if reply.kind == Kind::Response && reply.txn == txn && reply.id == id {
                return Ok(reply);
            }
        }
    }

    /// Send a request, wait for the response, and verify TLV 0x02 is SUCCESS.
    pub fn call(&self, msg: Message, timeout: Duration) -> Result<Message, Error> {
        let reply = self.request(msg, timeout)?;
        reply.result()?;
        Ok(reply)
    }
}

/// Parse a hex byte sequence (spaces, colons, hyphens, commas, and optional `0x` ignored).
pub fn parse_hex_bytes(input: &str) -> Result<Vec<u8>, Error> {
    let mut cleaned = String::with_capacity(input.len());
    for token in input.split(|c: char| c.is_whitespace() || c == ',' || c == ';') {
        if token.is_empty() {
            continue;
        }
        let t = token
            .strip_prefix("0x")
            .or_else(|| token.strip_prefix("0X"))
            .unwrap_or(token);
        for ch in t.chars() {
            if ch == ':' || ch == '-' || ch == '_' {
                continue;
            }
            if !ch.is_ascii_hexdigit() {
                return Err(Error::InvalidInput(format!("invalid hex character '{ch}'")));
            }
            cleaned.push(ch);
        }
    }
    if cleaned.len() % 2 != 0 {
        return Err(Error::InvalidInput("odd number of hex digits".to_owned()));
    }
    let mut out = Vec::with_capacity(cleaned.len() / 2);
    let bytes = cleaned.as_bytes();
    for chunk in bytes.chunks_exact(2) {
        let s = std::str::from_utf8(chunk).unwrap();
        let b = u8::from_str_radix(s, 16)
            .map_err(|_| Error::InvalidInput(format!("invalid hex byte '{s}'")))?;
        out.push(b);
    }
    Ok(out)
}

/// Parse a `u32` written in decimal or `0x`-prefixed hex.
pub fn parse_num_u32(input: &str) -> Result<u32, Error> {
    let s = input.trim();
    if s.is_empty() {
        return Err(Error::InvalidInput("empty number".to_owned()));
    }
    if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
        u32::from_str_radix(hex, 16).map_err(|_| Error::InvalidInput(format!("invalid hex u32 '{s}'")))
    } else {
        s.parse::<u32>()
            .map_err(|_| Error::InvalidInput(format!("invalid u32 '{s}'")))
    }
}

/// Parse a `u16` written in decimal or `0x`-prefixed hex.
pub fn parse_num_u16(input: &str) -> Result<u16, Error> {
    let v = parse_num_u32(input)?;
    u16::try_from(v).map_err(|_| Error::InvalidInput(format!("value {v:#x} exceeds u16")))
}

/// Parse raw TLV input in either format:
/// - Key-value pairs separated by whitespace/commas: `0x17:00 0x21:02000000` (empty value: `0x10:`)
/// - Raw wire TLV bytes: `17 01 00 00 21 04 00 02 00 00 00`
pub fn parse_tlv_spec(input: &str) -> Result<Vec<(u8, Vec<u8>)>, Error> {
    let trimmed = input.trim();
    if trimmed.is_empty() {
        return Ok(Vec::new());
    }
    if trimmed.contains('=') || trimmed.split_whitespace().any(|t| t.contains(':')) {
        let mut tlvs = Vec::new();
        for raw_tok in trimmed.split(|c: char| c.is_whitespace() || c == ',' || c == ';') {
            let tok = raw_tok.trim();
            if tok.is_empty() {
                continue;
            }
            let (tag_s, val_s) = tok
                .split_once(':')
                .or_else(|| tok.split_once('='))
                .ok_or_else(|| Error::InvalidInput(format!("expected TAG:HEX, got '{tok}'")))?;
            let tag_v = parse_num_u32(tag_s)?;
            let tag = u8::try_from(tag_v)
                .map_err(|_| Error::InvalidInput(format!("TLV tag {tag_v:#x} exceeds u8")))?;
            let val = parse_hex_bytes(val_s)?;
            tlvs.push((tag, val));
        }
        Ok(tlvs)
    } else {
        let wire = parse_hex_bytes(trimmed)?;
        decode_tlvs(&wire)
    }
}

/// Concise TLV summary for error logs (e.g. `msg=0x0033 tlvs: 0x17(1B)=00, 0x2f(64B,1b)=...`).
pub fn summarize_tlvs(msg: &Message) -> String {
    let mut parts = Vec::new();
    for (tag, val) in msg.tlvs() {
        let preview = if val.is_empty() {
            String::new()
        } else if val.len() <= 8 {
            val.iter().map(|b| format!("{b:02x}")).collect::<String>()
        } else {
            let head: String = val[..4].iter().map(|b| format!("{b:02x}")).collect();
            let tail: String = val[val.len() - 2..].iter().map(|b| format!("{b:02x}")).collect();
            format!("{head}..{tail}")
        };
        if val.len() >= 8 {
            let bits: u32 = val.iter().map(|b| b.count_ones()).sum();
            parts.push(format!("{tag:#04x}({}B,{bits}b)={preview}", val.len()));
        } else {
            parts.push(format!("{tag:#04x}({}B)={preview}", val.len()));
        }
    }
    format!("msg={:#06x} tlvs: {}", msg.id, parts.join(", "))
}

/// Format bytes as space-separated lowercase hex.
pub fn format_hex(bytes: &[u8]) -> String {
    bytes
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect::<Vec<_>>()
        .join(" ")
}

/// Format printable ASCII bytes, replacing non-ASCII/control with `.`.
pub fn format_ascii(bytes: &[u8]) -> String {
    bytes
        .iter()
        .map(|&b| if (0x20..=0x7e).contains(&b) { b as char } else { '.' })
        .collect()
}

/// Optional decoded LE integer hint for compact TLV inspection.
pub fn format_le_hint(bytes: &[u8]) -> String {
    match bytes.len() {
        1 => format!("u8={} i8={}", bytes[0], bytes[0] as i8),
        2 => {
            let v = u16::from_le_bytes([bytes[0], bytes[1]]);
            format!("u16={} ({v:#06x}) i16={}", v, v as i16)
        }
        4 => {
            let v = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
            format!("u32={} ({v:#010x}) i32={}", v, v as i32)
        }
        8 => {
            let v = u64::from_le_bytes(bytes.try_into().unwrap());
            format!("u64={v} ({v:#018x})")
        }
        _ => String::new(),
    }
}

/// Human-readable multiline decode of a raw QMI response.
pub fn format_raw_response(service_id: u32, msg: &Message) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "SVC {service_id:#04x} ({})  {}  MSG {:#06x}  TXN {}\n",
        service::name(service_id),
        msg.kind.as_str(),
        msg.id,
        msg.txn
    ));
    match msg.result() {
        Ok(()) => out.push_str("Result: OK (0x0000)\n"),
        Err(e) => out.push_str(&format!("Result: {e}\n")),
    }
    for (tag, val) in msg.tlvs() {
        let hint = format_le_hint(val);
        let hint_part = if hint.is_empty() {
            String::new()
        } else {
            format!("  [{hint}]")
        };
        out.push_str(&format!(
            "  TLV {tag:#04x} len={:3}: {}  |{}|{hint_part}\n",
            val.len(),
            format_hex(val),
            format_ascii(val),
        ));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn message_round_trip() {
        let mut msg = Message::request(0x0033).with(0x17, [0]).with(0x21, 2u32.to_le_bytes());
        msg.txn = 9;
        let wire = msg.encode();
        assert_eq!(&wire[0..7], &[0, 9, 0, 0x33, 0, 11, 0]);
        assert_eq!(Message::decode(&wire).unwrap(), msg);
    }

    #[test]
    fn result_tlv_ok_and_err() {
        let ok = Message::response(1, 0x0024).with_ok_result();
        assert!(ok.result().is_ok());
        let err = Message::response(1, 0x0024).with_err_result(ERR_INFO_UNAVAILABLE);
        assert!(matches!(err.result(), Err(Error::Qmi(ERR_INFO_UNAVAILABLE))));
        assert!(err.result().unwrap_err().is_not_ready());
        let missing = Message::response(1, 0x0024);
        assert!(matches!(missing.result(), Err(Error::Malformed(_))));
    }

    #[test]
    fn rejects_malformed_messages() {
        assert!(Message::decode(&[0, 1, 2]).is_err());
        assert!(Message::decode(&[9, 0, 0, 1, 0, 0, 0]).is_err());
        assert!(Message::decode(&[2, 0, 0, 1, 0, 5, 0, 1, 0, 0]).is_err());
        assert!(Message::decode(&[2, 0, 0, 1, 0, 4, 0, 1, 9, 0, 0]).is_err());
    }

    #[test]
    fn parses_tlv_specs_both_formats() {
        assert!(parse_tlv_spec("").unwrap().is_empty());
        let kv = parse_tlv_spec("0x17:00 0x21=02000000 0x10:").unwrap();
        assert_eq!(
            kv,
            vec![
                (0x17, vec![0x00]),
                (0x21, vec![0x02, 0x00, 0x00, 0x00]),
                (0x10, vec![]),
            ]
        );
        let raw = parse_tlv_spec("17 01 00 00 21 04 00 02 00 00 00").unwrap();
        assert_eq!(
            raw,
            vec![(0x17, vec![0x00]), (0x21, vec![0x02, 0x00, 0x00, 0x00])]
        );
        assert!(parse_tlv_spec("0x17:abc").is_err());
        assert!(parse_tlv_spec("0x1ff:00").is_err());
    }

    #[test]
    fn formats_hex_ascii_and_hints() {
        assert_eq!(format_hex(&[0x0a, 0xff]), "0a ff");
        assert_eq!(format_ascii(&[b'O', b'K', 0x00, 0x80]), "OK..");
        assert!(format_le_hint(&[0x02, 0x00, 0x00, 0x00]).contains("u32=2"));
        assert!(format_le_hint(&[0x89, 0xff]).contains("i16=-119"));
        let mut mask = vec![0u8; 64];
        mask[9] = 0x20; // n78
        let msg = Message::request(0x0033).with(0x17, [0x00]).with(0x2f, mask);
        let s = summarize_tlvs(&msg);
        assert!(s.contains("msg=0x0033"));
        assert!(s.contains("0x17(1B)=00"));
        assert!(s.contains("0x2f(64B,1b)="));
        let wrapped = Error::Qmi(ERR_INVALID_ARG).with_context("step=nr-sa");
        assert!(wrapped.to_string().contains("InvalidArgument"));
        assert!(wrapped.to_string().contains("step=nr-sa"));
    }

    #[test]
    fn error_codes_and_classifiers_match_libqmi() {
        assert_eq!(service::name(service::QOS), "QOS");
        assert_eq!(ERR_NO_NETWORK_FOUND, 0x000d);
        assert_eq!(error_name(0x000d), "NoNetworkFound");
        assert_eq!(ERR_CALL_FAILED, 0x000e);
        assert_eq!(error_name(0x000e), "CallFailed");
        assert_eq!(error_name(ERR_ACCESS_DENIED), "AccessDenied");
        assert_eq!(error_name(ERR_NO_PERMISSION), "NoPermission");
        assert_eq!(error_name(ERR_INCOMPATIBLE_STATE), "IncompatibleState");
        assert!(Error::Qmi(ERR_NO_EFFECT).with_context("step=mode").is_no_effect());
        assert!(!Error::Qmi(ERR_INVALID_ARG).is_no_effect());
        assert!(!Error::Qmi(ERR_INFO_UNAVAILABLE).is_transport_error());
        assert!(Error::Timeout.is_transport_error());
        assert!(Error::ServiceNotFound(service::NAS).is_transport_error());
    }
}
