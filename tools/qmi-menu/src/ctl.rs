//! QMI_CTL (service 0x00) CID allocation/release and optional QMUX envelope codec.
//!
//! Note: On mainline Linux QRTR, non-CTL services (`DMS`, `NAS`, ...) assign an
//! implicit client per AF_QIPCRTR socket and use the 7-byte header in `qmi.rs`.
//! This module implements standard QMI_CTL (0x0022 Allocate CID / 0x0023 Release CID)
//! 6-byte framing and QMUX headers for modems/transports that expose QMI_CTL.

use std::cell::Cell;
use std::time::{Duration, Instant};

use crate::qmi::{decode_tlvs, Error, TLV_RESULT};
use crate::qrtr::{Addr, Socket};

pub const SERVICE_CTL: u32 = 0x00;
pub const ALLOCATE_CID: u16 = 0x0022;
pub const RELEASE_CID: u16 = 0x0023;

pub const CTL_FLAG_REQUEST: u8 = 0x00;
pub const CTL_FLAG_RESPONSE: u8 = 0x01;
pub const CTL_FLAG_INDICATION: u8 = 0x02;

/// QMUX framing marker (`tf`).
pub const QMUX_MARKER: u8 = 0x01;

/// A QMI_CTL message with 6-byte header (`flags u8, txn u8, msg_id u16, len u16`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CtlMessage {
    pub flags: u8,
    pub txn: u8,
    pub id: u16,
    tlvs: Vec<(u8, Vec<u8>)>,
}

impl CtlMessage {
    pub fn request(id: u16) -> Self {
        Self {
            flags: CTL_FLAG_REQUEST,
            txn: 0,
            id,
            tlvs: Vec::new(),
        }
    }

    pub fn response(txn: u8, id: u16) -> Self {
        Self {
            flags: CTL_FLAG_RESPONSE,
            txn,
            id,
            tlvs: Vec::new(),
        }
    }

    pub fn with(mut self, tag: u8, value: impl Into<Vec<u8>>) -> Self {
        self.tlvs.push((tag, value.into()));
        self
    }

    pub fn tlv(&self, tag: u8) -> Option<&[u8]> {
        self.tlvs
            .iter()
            .find(|(k, _)| *k == tag)
            .map(|(_, v)| v.as_slice())
    }

    pub fn result(&self) -> Result<(), Error> {
        match self.tlv(TLV_RESULT) {
            Some(&[r0, r1, e0, e1]) => match u16::from_le_bytes([r0, r1]) {
                0 => Ok(()),
                _ => Err(Error::Qmi(u16::from_le_bytes([e0, e1]))),
            },
            _ => Err(Error::Malformed("missing QMI_CTL result TLV 0x02")),
        }
    }

    pub fn encode(&self) -> Vec<u8> {
        let body: usize = self.tlvs.iter().map(|(_, v)| 3 + v.len()).sum();
        let mut out = Vec::with_capacity(6 + body);
        out.push(self.flags);
        out.push(self.txn);
        out.extend_from_slice(&self.id.to_le_bytes());
        out.extend_from_slice(&(body as u16).to_le_bytes());
        for (tag, val) in &self.tlvs {
            out.push(*tag);
            out.extend_from_slice(&(val.len() as u16).to_le_bytes());
            out.extend_from_slice(val);
        }
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, Error> {
        if buf.len() < 6 {
            return Err(Error::Malformed("short QMI_CTL header (< 6 bytes)"));
        }
        let id = u16::from_le_bytes([buf[2], buf[3]]);
        let len = u16::from_le_bytes([buf[4], buf[5]]) as usize;
        if len != buf.len() - 6 {
            return Err(Error::Malformed("QMI_CTL payload length mismatch"));
        }
        let tlvs = decode_tlvs(&buf[6..])?;
        Ok(Self {
            flags: buf[0],
            txn: buf[1],
            id,
            tlvs,
        })
    }
}

/// Standard 6-byte QMUX envelope (`tf=0x01, len u16, flags u8, service u8, cid u8`).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct QmuxFrame {
    pub flags: u8,
    pub service: u8,
    pub cid: u8,
    pub payload: Vec<u8>,
}

impl QmuxFrame {
    pub fn encode(&self) -> Vec<u8> {
        let length = (5 + self.payload.len()) as u16;
        let mut out = Vec::with_capacity(6 + self.payload.len());
        out.push(QMUX_MARKER);
        out.extend_from_slice(&length.to_le_bytes());
        out.push(self.flags);
        out.push(self.service);
        out.push(self.cid);
        out.extend_from_slice(&self.payload);
        out
    }

    pub fn decode(buf: &[u8]) -> Result<Self, Error> {
        if buf.len() < 6 || buf[0] != QMUX_MARKER {
            return Err(Error::Malformed("invalid QMUX marker or short header"));
        }
        let length = u16::from_le_bytes([buf[1], buf[2]]) as usize;
        if length + 1 != buf.len() || length < 5 {
            return Err(Error::Malformed("QMUX length mismatch"));
        }
        Ok(Self {
            flags: buf[3],
            service: buf[4],
            cid: buf[5],
            payload: buf[6..].to_vec(),
        })
    }
}

/// Build QMI_CTL Allocate CID (0x0022) request for `service`.
pub fn allocate_cid_request(service: u8) -> CtlMessage {
    CtlMessage::request(ALLOCATE_CID).with(0x01, [service])
}

/// Parse QMI_CTL Allocate CID (0x0022) response -> `(service, cid)`.
pub fn parse_allocate_cid_response(msg: &CtlMessage) -> Result<(u8, u8), Error> {
    msg.result()?;
    match msg.tlv(0x01) {
        Some(&[service, cid]) => Ok((service, cid)),
        _ => Err(Error::Malformed("missing allocation info TLV 0x01")),
    }
}

/// Build QMI_CTL Release CID (0x0023) request for `(service, cid)`.
pub fn release_cid_request(service: u8, cid: u8) -> CtlMessage {
    CtlMessage::request(RELEASE_CID).with(0x01, [service, cid])
}

/// Parse QMI_CTL Release CID (0x0023) response -> `(service, cid)`.
pub fn parse_release_cid_response(msg: &CtlMessage) -> Result<(u8, u8), Error> {
    msg.result()?;
    match msg.tlv(0x01) {
        Some(&[service, cid]) => Ok((service, cid)),
        _ => Err(Error::Malformed("missing release info TLV 0x01")),
    }
}

/// QRTR-backed QMI_CTL client (for modems exposing service 0x00).
pub struct CtlClient {
    sock: Socket,
    addr: Addr,
    next_txn: Cell<u8>,
}

impl CtlClient {
    pub fn connect(lookup_timeout: Duration) -> Result<Self, Error> {
        let svc = crate::qrtr::find(SERVICE_CTL, lookup_timeout)?
            .ok_or(Error::ServiceNotFound(SERVICE_CTL))?;
        Ok(Self {
            sock: Socket::new()?,
            addr: svc.addr,
            next_txn: Cell::new(1),
        })
    }

    fn alloc_txn(&self) -> u8 {
        let t = self.next_txn.get();
        self.next_txn.set(t.checked_add(1).unwrap_or(1));
        t
    }

    pub fn request(&self, mut msg: CtlMessage, timeout: Duration) -> Result<CtlMessage, Error> {
        let txn = self.alloc_txn();
        msg.flags = CTL_FLAG_REQUEST;
        msg.txn = txn;
        let id = msg.id;
        self.sock.send_to(&msg.encode(), self.addr)?;

        let deadline = Instant::now() + timeout;
        let mut buf = [0u8; 4096];
        loop {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() {
                return Err(Error::Timeout);
            }
            let Some((n, from)) = self.sock.recv_from_timeout(&mut buf, remaining)? else {
                continue;
            };
            if from != self.addr {
                continue;
            }
            let Ok(reply) = CtlMessage::decode(&buf[..n]) else {
                continue;
            };
            if reply.flags == CTL_FLAG_RESPONSE && reply.txn == txn && reply.id == id {
                return Ok(reply);
            }
        }
    }

    pub fn allocate_cid(&self, service: u8, timeout: Duration) -> Result<u8, Error> {
        let reply = self.request(allocate_cid_request(service), timeout)?;
        let (svc, cid) = parse_allocate_cid_response(&reply)?;
        if svc != service {
            return Err(Error::Malformed("allocated CID service mismatch"));
        }
        Ok(cid)
    }

    pub fn release_cid(&self, service: u8, cid: u8, timeout: Duration) -> Result<(), Error> {
        let reply = self.request(release_cid_request(service, cid), timeout)?;
        let _ = parse_release_cid_response(&reply)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allocate_and_release_cid_round_trip() {
        let mut req = allocate_cid_request(0x03);
        req.txn = 5;
        let wire = req.encode();
        assert_eq!(&wire, &[0x00, 0x05, 0x22, 0x00, 0x04, 0x00, 0x01, 0x01, 0x00, 0x03]);
        assert_eq!(CtlMessage::decode(&wire).unwrap(), req);

        let resp = CtlMessage::response(5, ALLOCATE_CID)
            .with(TLV_RESULT, [0, 0, 0, 0])
            .with(0x01, [0x03, 0x0c]);
        assert_eq!(parse_allocate_cid_response(&resp).unwrap(), (0x03, 0x0c));

        let rel = release_cid_request(0x03, 0x0c);
        assert_eq!(rel.id, RELEASE_CID);
        assert_eq!(rel.tlv(0x01), Some(&[0x03, 0x0c][..]));

        let rel_resp = CtlMessage::response(6, RELEASE_CID)
            .with(TLV_RESULT, [0, 0, 0, 0])
            .with(0x01, [0x03, 0x0c]);
        assert_eq!(parse_release_cid_response(&rel_resp).unwrap(), (0x03, 0x0c));
    }

    #[test]
    fn qmux_frame_round_trip_and_errors() {
        let ctl = allocate_cid_request(0x02).encode();
        let frame = QmuxFrame {
            flags: 0x00,
            service: 0x00,
            cid: 0x00,
            payload: ctl.clone(),
        };
        let wire = frame.encode();
        assert_eq!(wire[0], QMUX_MARKER);
        assert_eq!(QmuxFrame::decode(&wire).unwrap(), frame);

        assert!(QmuxFrame::decode(&[0x02, 5, 0, 0, 0, 0]).is_err());
        assert!(CtlMessage::decode(&[0, 1, 2]).is_err());

        let err = CtlMessage::response(1, ALLOCATE_CID).with(TLV_RESULT, [1, 0, 0x05, 0]);
        assert!(matches!(parse_allocate_cid_response(&err), Err(Error::Qmi(0x05))));
    }
}
