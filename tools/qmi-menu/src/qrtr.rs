//! Pure-Rust QRTR datagram socket and name-service lookup (no libqrtr C library).
//! Uses Linux `AF_QIPCRTR` (42) with an ephemeral local port (`port = 0`), which
//! works without root when the kernel allows AF_QIPCRTR sockets.

use std::io;
use std::mem;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::time::{Duration, Instant};

pub const AF_QIPCRTR: libc::c_int = 42;
/// Kernel name-service control port on the local node.
pub const PORT_CTRL: u32 = 0xffff_fffe;

pub const TYPE_BYE: u32 = 2;
pub const TYPE_NEW_SERVER: u32 = 4;
pub const TYPE_DEL_SERVER: u32 = 5;
pub const TYPE_DEL_CLIENT: u32 = 6;
pub const TYPE_NEW_LOOKUP: u32 = 10;
pub const TYPE_DEL_LOOKUP: u32 = 11;

/// A QRTR `(node, port)` address.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub struct Addr {
    pub node: u32,
    pub port: u32,
}

#[repr(C)]
struct SockaddrQrtr {
    family: libc::sa_family_t,
    node: u32,
    port: u32,
}

const SOCKADDR_LEN: libc::socklen_t = mem::size_of::<SockaddrQrtr>() as libc::socklen_t;

impl SockaddrQrtr {
    fn new(addr: Addr) -> Self {
        Self {
            family: AF_QIPCRTR as libc::sa_family_t,
            node: addr.node,
            port: addr.port,
        }
    }

    fn zeroed() -> Self {
        Self::new(Addr { node: 0, port: 0 })
    }

    fn addr(&self) -> Addr {
        Addr {
            node: self.node,
            port: self.port,
        }
    }
}

/// A synchronous QRTR datagram socket bound to an ephemeral local port.
pub struct Socket {
    fd: OwnedFd,
}

impl Socket {
    pub fn new() -> io::Result<Self> {
        let flags = libc::SOCK_DGRAM | libc::SOCK_CLOEXEC;
        // SAFETY: plain socket(2); fd is wrapped in OwnedFd immediately.
        let raw = unsafe { libc::socket(AF_QIPCRTR, flags, 0) };
        if raw < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: raw is a valid, uniquely owned file descriptor.
        let sock = Self {
            fd: unsafe { OwnedFd::from_raw_fd(raw) },
        };
        // Bind explicitly to port 0 so receives work before the first send.
        let local = sock.local_addr()?;
        let sa = SockaddrQrtr::new(Addr {
            node: local.node,
            port: 0,
        });
        // SAFETY: sa is a properly initialized sockaddr_qrtr.
        let rc = unsafe { libc::bind(sock.fd.as_raw_fd(), (&raw const sa).cast(), SOCKADDR_LEN) };
        if rc < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(sock)
    }

    pub fn local_addr(&self) -> io::Result<Addr> {
        let mut sa = SockaddrQrtr::zeroed();
        let mut len = SOCKADDR_LEN;
        // SAFETY: sa and len point to valid writable storage.
        let rc = unsafe { libc::getsockname(self.fd.as_raw_fd(), (&raw mut sa).cast(), &mut len) };
        if rc < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(sa.addr())
    }

    pub fn send_to(&self, buf: &[u8], to: Addr) -> io::Result<usize> {
        let sa = SockaddrQrtr::new(to);
        // SAFETY: buf and sa remain valid for the duration of sendto(2).
        let n = unsafe {
            libc::sendto(
                self.fd.as_raw_fd(),
                buf.as_ptr().cast(),
                buf.len(),
                0,
                (&raw const sa).cast(),
                SOCKADDR_LEN,
            )
        };
        if n < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok(n as usize)
        }
    }

    /// Wait until readable up to `timeout`. Returns `Ok(false)` on timeout.
    pub fn poll_read(&self, timeout: Duration) -> io::Result<bool> {
        let ms = timeout.as_millis().min(i32::MAX as u128) as libc::c_int;
        let mut pfd = libc::pollfd {
            fd: self.fd.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // SAFETY: pfd points to a valid single pollfd struct.
        let rc = unsafe { libc::poll(&mut pfd, 1, ms) };
        if rc < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                return Ok(false);
            }
            return Err(err);
        }
        Ok(rc > 0 && (pfd.revents & (libc::POLLIN | libc::POLLERR | libc::POLLHUP)) != 0)
    }

    pub fn recv_from(&self, buf: &mut [u8]) -> io::Result<(usize, Addr)> {
        let mut sa = SockaddrQrtr::zeroed();
        let mut len = SOCKADDR_LEN;
        // SAFETY: buf, sa, and len are writable for recvfrom(2).
        let n = unsafe {
            libc::recvfrom(
                self.fd.as_raw_fd(),
                buf.as_mut_ptr().cast(),
                buf.len(),
                0,
                (&raw mut sa).cast(),
                &mut len,
            )
        };
        if n < 0 {
            Err(io::Error::last_os_error())
        } else {
            Ok((n as usize, sa.addr()))
        }
    }

    pub fn recv_from_timeout(&self, buf: &mut [u8], timeout: Duration) -> io::Result<Option<(usize, Addr)>> {
        if !self.poll_read(timeout)? {
            return Ok(None);
        }
        self.recv_from(buf).map(Some)
    }

    pub fn raw_fd(&self) -> libc::c_int {
        self.fd.as_raw_fd()
    }

    /// Publish a service using explicit `(version, instance)` fields (libqrtr wire order:
    /// `raw_instance = (instance << 8) | version`). Used by DIAG service 4097.
    pub fn publish_raw(&self, service: u32, version: u16, instance: u16) -> io::Result<()> {
        let local = self.local_addr()?;
        let raw_inst = pack_raw_instance(version, instance);
        let pkt = build_ctrl_packet(TYPE_NEW_SERVER, service, raw_inst, 0, 0);
        self.send_to(
            &pkt,
            Addr {
                node: local.node,
                port: PORT_CTRL,
            },
        )?;
        Ok(())
    }

    /// Unpublish a service previously registered with `publish_raw`.
    pub fn unpublish_raw(&self, service: u32, version: u16, instance: u16) -> io::Result<()> {
        let local = self.local_addr()?;
        let raw_inst = pack_raw_instance(version, instance);
        let pkt = build_ctrl_packet(TYPE_DEL_SERVER, service, raw_inst, local.node, local.port);
        self.send_to(
            &pkt,
            Addr {
                node: local.node,
                port: PORT_CTRL,
            },
        )?;
        Ok(())
    }

    /// Register a lookup for `(service, version, instance)` using explicit libqrtr packing.
    pub fn lookup_raw(&self, service: u32, version: u16, instance: u16) -> io::Result<()> {
        let local = self.local_addr()?;
        let raw_inst = pack_raw_instance(version, instance);
        let pkt = build_ctrl_packet(TYPE_NEW_LOOKUP, service, raw_inst, 0, 0);
        self.send_to(
            &pkt,
            Addr {
                node: local.node,
                port: PORT_CTRL,
            },
        )?;
        Ok(())
    }

    /// Remove a lookup previously registered with `lookup_raw`.
    pub fn remove_lookup_raw(&self, service: u32, version: u16, instance: u16) -> io::Result<()> {
        let local = self.local_addr()?;
        let raw_inst = pack_raw_instance(version, instance);
        let pkt = build_ctrl_packet(TYPE_DEL_LOOKUP, service, raw_inst, local.node, local.port);
        self.send_to(
            &pkt,
            Addr {
                node: local.node,
                port: PORT_CTRL,
            },
        )?;
        Ok(())
    }
}

/// A service entry reported by the QRTR name service.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Service {
    pub id: u32,
    pub version: u8,
    pub instance: u32,
    pub addr: Addr,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Event {
    Up(Service),
    Down(Service),
    /// Sentinel record terminating the initial service listing.
    Listed,
}

/// Pack `(version, instance)` identically to `libqrtr`: `(instance << 8) | version`.
pub const fn pack_raw_instance(version: u16, instance: u16) -> u32 {
    ((instance as u32) << 8) | (version as u32)
}

/// Build a generic 20-byte QRTR name-service control packet.
pub fn build_ctrl_packet(
    cmd: u32,
    service: u32,
    raw_instance: u32,
    node: u32,
    port: u32,
) -> [u8; 20] {
    let mut pkt = [0u8; 20];
    pkt[0..4].copy_from_slice(&cmd.to_le_bytes());
    pkt[4..8].copy_from_slice(&service.to_le_bytes());
    pkt[8..12].copy_from_slice(&raw_instance.to_le_bytes());
    pkt[12..16].copy_from_slice(&node.to_le_bytes());
    pkt[16..20].copy_from_slice(&port.to_le_bytes());
    pkt
}

/// Build a 20-byte `TYPE_NEW_LOOKUP` control packet for `service` (0 = all services).
pub fn build_lookup_packet(service: u32) -> [u8; 20] {
    build_ctrl_packet(TYPE_NEW_LOOKUP, service, 0, 0, 0)
}

/// Parse a raw 20-byte QRTR control packet into `(cmd, service, raw_instance, addr)`.
pub fn try_parse_raw_ctrl(pkt: &[u8]) -> Option<(u32, u32, u32, Addr)> {
    if pkt.len() < 20 {
        return None;
    }
    let word = |i: usize| u32::from_le_bytes(pkt[i * 4..i * 4 + 4].try_into().unwrap());
    Some((
        word(0),
        word(1),
        word(2),
        Addr {
            node: word(3),
            port: word(4),
        },
    ))
}

/// Parse a QRTR control packet from `PORT_CTRL`.
pub fn parse_ctrl(pkt: &[u8]) -> Option<Event> {
    if pkt.len() < 20 {
        return None;
    }
    let word = |i: usize| u32::from_le_bytes(pkt[i * 4..i * 4 + 4].try_into().unwrap());
    let (cmd, id, raw_instance, node, port) = (word(0), word(1), word(2), word(3), word(4));
    let service = Service {
        id,
        version: raw_instance as u8,
        instance: raw_instance >> 8,
        addr: Addr { node, port },
    };
    match cmd {
        TYPE_NEW_SERVER if id == 0 && port == 0 => Some(Event::Listed),
        TYPE_NEW_SERVER => Some(Event::Up(service)),
        TYPE_DEL_SERVER => Some(Event::Down(service)),
        _ => None,
    }
}

/// List currently registered instances of `service` (0 = all services).
pub fn list_services(service: u32, timeout: Duration) -> io::Result<Vec<Service>> {
    let sock = Socket::new()?;
    let ns = Addr {
        node: sock.local_addr()?.node,
        port: PORT_CTRL,
    };
    let pkt = build_lookup_packet(service);
    sock.send_to(&pkt, ns)?;

    let deadline = Instant::now() + timeout;
    let mut out = Vec::new();
    let mut buf = [0u8; 64];
    loop {
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "QRTR service lookup timed out",
            ));
        }
        let Some((n, from)) = sock.recv_from_timeout(&mut buf, remaining)? else {
            continue;
        };
        if from.port != PORT_CTRL {
            continue;
        }
        match parse_ctrl(&buf[..n]) {
            Some(Event::Up(s)) => out.push(s),
            Some(Event::Listed) => return Ok(out),
            Some(Event::Down(_)) | None => {}
        }
    }
}

/// Find the lowest-instance entry for `service` currently registered on QRTR.
pub fn find(service: u32, timeout: Duration) -> io::Result<Option<Service>> {
    let mut best: Option<Service> = None;
    for svc in list_services(service, timeout)? {
        if svc.id == service && best.map_or(true, |b| svc.instance < b.instance) {
            best = Some(svc);
        }
    }
    Ok(best)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn pkt(words: [u32; 5]) -> Vec<u8> {
        words.iter().flat_map(|w| w.to_le_bytes()).collect()
    }

    #[test]
    fn splits_version_and_instance() {
        let ev = parse_ctrl(&pkt([TYPE_NEW_SERVER, 3, 0x0207, 1, 42]));
        assert_eq!(
            ev,
            Some(Event::Up(Service {
                id: 3,
                version: 7,
                instance: 2,
                addr: Addr { node: 1, port: 42 },
            }))
        );
    }

    #[test]
    fn handles_listed_del_and_short_packets() {
        assert_eq!(
            parse_ctrl(&pkt([TYPE_NEW_SERVER, 0, 0, 0, 0])),
            Some(Event::Listed)
        );
        assert!(matches!(
            parse_ctrl(&pkt([TYPE_DEL_SERVER, 2, 0x01, 0, 9])),
            Some(Event::Down(Service { id: 2, .. }))
        ));
        assert_eq!(parse_ctrl(&pkt([99, 0, 0, 0, 0])), None);
        assert_eq!(parse_ctrl(&[0; 12]), None);
    }

    #[test]
    fn encodes_lookup_packet() {
        let pkt = build_lookup_packet(0x03);
        assert_eq!(&pkt[0..4], &TYPE_NEW_LOOKUP.to_le_bytes());
        assert_eq!(&pkt[4..8], &3u32.to_le_bytes());
        assert!(pkt[8..].iter().all(|&b| b == 0));
    }

    #[test]
    fn encodes_and_parses_diag_publish_ctrl_packets() {
        // DIAG uses instance_base + DIAG_INSTANCE_* in the `version` arg (instance=0).
        assert_eq!(pack_raw_instance(0, 0), 0);
        assert_eq!(pack_raw_instance(1, 0), 1);
        assert_eq!(pack_raw_instance(2, 0), 2);

        let pub_data = build_ctrl_packet(TYPE_NEW_SERVER, 4097, pack_raw_instance(2, 0), 0, 0);
        assert_eq!(
            try_parse_raw_ctrl(&pub_data),
            Some((TYPE_NEW_SERVER, 4097, 2, Addr { node: 0, port: 0 }))
        );

        let del_cntl = build_ctrl_packet(TYPE_DEL_SERVER, 4097, pack_raw_instance(0, 0), 1, 77);
        assert_eq!(
            try_parse_raw_ctrl(&del_cntl),
            Some((TYPE_DEL_SERVER, 4097, 0, Addr { node: 1, port: 77 }))
        );

        let bye = build_ctrl_packet(TYPE_BYE, 0, 0, 3, 0);
        assert_eq!(
            try_parse_raw_ctrl(&bye),
            Some((TYPE_BYE, 0, 0, Addr { node: 3, port: 0 }))
        );
    }
}
