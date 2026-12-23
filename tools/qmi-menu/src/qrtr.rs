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

pub const TYPE_NEW_SERVER: u32 = 4;
pub const TYPE_DEL_SERVER: u32 = 5;
pub const TYPE_NEW_LOOKUP: u32 = 10;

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

/// Build a 20-byte `TYPE_NEW_LOOKUP` control packet for `service` (0 = all services).
pub fn build_lookup_packet(service: u32) -> [u8; 20] {
    let mut pkt = [0u8; 20];
    pkt[0..4].copy_from_slice(&TYPE_NEW_LOOKUP.to_le_bytes());
    pkt[4..8].copy_from_slice(&service.to_le_bytes());
    pkt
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
}
