//! Minimal mDNS responder: advertises one Quick Share endpoint.
use std::io;
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, UdpSocket};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

pub const SERVICE: &str = "_FC9F5ED42C8A._tcp.local";
const META: &str = "_services._dns-sd._udp.local";
const GROUP: Ipv4Addr = Ipv4Addr::new(224, 0, 0, 251);
const PORT: u16 = 5353;
const A: u16 = 1;
const PTR: u16 = 12;
const TXT: u16 = 16;
const SRV: u16 = 33;
const ANY: u16 = 255;
const FLUSH: u16 = 0x8000;

pub fn b64url(data: &[u8]) -> String {
    const T: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut out = String::new();
    for c in data.chunks(3) {
        let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
        for i in 0..=c.len() {
            out.push(T[(n >> (18 - 6 * i) & 63) as usize] as char);
        }
    }
    out
}

/// Service instance name: PCP, endpoint ID, service ID, two zero bytes.
pub fn instance_name(endpoint_id: &[u8; 4]) -> String {
    let mut b = vec![0x23];
    b.extend_from_slice(endpoint_id);
    b.extend_from_slice(&[0xFC, 0x9F, 0x5E, 0, 0]);
    b64url(&b)
}

/// Endpoint info: visible, type = tablet, 16 identity bytes, device name.
pub fn endpoint_info(random: &[u8; 16], name: &str) -> Vec<u8> {
    let name = &name.as_bytes()[..name.len().min(255)];
    let mut b = vec![2 << 1];
    b.extend_from_slice(random);
    b.push(name.len() as u8);
    b.extend_from_slice(name);
    b
}

#[derive(Debug, PartialEq)]
pub struct Question {
    pub name: String,
    pub qtype: u16,
    pub unicast: bool,
}

fn read_name(p: &[u8], mut at: usize) -> Option<(String, usize)> {
    let (mut name, mut end, mut jumps) = (String::new(), None, 0);
    loop {
        let len = *p.get(at)? as usize;
        if len & 0xC0 == 0xC0 {
            let to = (len & 0x3F) << 8 | *p.get(at + 1)? as usize;
            end.get_or_insert(at + 2);
            jumps += 1;
            if jumps > 16 {
                return None;
            }
            at = to;
        } else if len == 0 {
            return Some((name, end.unwrap_or(at + 1)));
        } else if len > 63 || name.len() > 255 {
            return None;
        } else {
            if !name.is_empty() {
                name.push('.');
            }
            name.push_str(&String::from_utf8_lossy(p.get(at + 1..at + 1 + len)?));
            at += 1 + len;
        }
    }
}

pub fn parse_questions(p: &[u8]) -> Vec<Question> {
    let mut out = vec![];
    if p.len() < 12 || p[2] & 0x80 != 0 {
        return out; // too short, or a response
    }
    let mut at = 12;
    for _ in 0..u16::from_be_bytes([p[4], p[5]]) {
        let Some((name, next)) = read_name(p, at) else { break };
        let Some(t) = p.get(next..next + 4) else { break };
        let class = u16::from_be_bytes([t[2], t[3]]);
        out.push(Question { name, qtype: u16::from_be_bytes([t[0], t[1]]), unicast: class & 0x8000 != 0 });
        at = next + 4;
    }
    out
}

fn put_name(b: &mut Vec<u8>, name: &str) {
    for label in name.split('.') {
        b.push(label.len() as u8);
        b.extend_from_slice(label.as_bytes());
    }
    b.push(0);
}

pub struct Service {
    pub instance: String,
    pub host: String,
    pub ip: Ipv4Addr,
    pub port: u16,
    pub txt: String,
}

impl Service {
    fn full(&self) -> String {
        format!("{}.{}", self.instance, SERVICE)
    }

    fn matches(&self, q: &Question) -> bool {
        let is = |n: &str, types: &[u16]| q.name.eq_ignore_ascii_case(n) && (q.qtype == ANY || types.contains(&q.qtype));
        is(SERVICE, &[PTR]) || is(META, &[PTR]) || is(&self.full(), &[SRV, TXT]) || is(&self.host, &[A])
    }

    /// Every record in one packet; `legacy` answers a non-mDNS resolver.
    pub fn packet(&self, ttl: u32, id: u16, legacy: Option<&Question>) -> Vec<u8> {
        let mut b = vec![];
        for v in [id, 0x8400, legacy.is_some() as u16, 5, 0, 0] {
            b.extend_from_slice(&v.to_be_bytes());
        }
        if let Some(q) = legacy {
            put_name(&mut b, &q.name);
            b.extend_from_slice(&q.qtype.to_be_bytes());
            b.extend_from_slice(&1u16.to_be_bytes());
        }
        let flush = if legacy.is_some() { 0 } else { FLUSH };
        let mut rr = |name: &str, t: u16, class: u16, data: Vec<u8>| {
            put_name(&mut b, name);
            b.extend_from_slice(&t.to_be_bytes());
            b.extend_from_slice(&class.to_be_bytes());
            b.extend_from_slice(&ttl.to_be_bytes());
            b.extend_from_slice(&(data.len() as u16).to_be_bytes());
            b.extend_from_slice(&data);
        };
        let enc = |n: &str| {
            let mut d = vec![];
            put_name(&mut d, n);
            d
        };
        let full = self.full();
        rr(SERVICE, PTR, 1, enc(&full));
        rr(META, PTR, 1, enc(SERVICE));
        let mut srv = vec![0, 0, 0, 0];
        srv.extend_from_slice(&self.port.to_be_bytes());
        srv.extend(enc(&self.host));
        rr(&full, SRV, 1 | flush, srv);
        let mut txt = vec![self.txt.len() as u8];
        txt.extend_from_slice(self.txt.as_bytes());
        rr(&full, TXT, 1 | flush, txt);
        rr(&self.host, A, 1 | flush, self.ip.octets().to_vec());
        b
    }

    pub fn run(&self, stop: &AtomicBool, until: Instant) -> io::Result<()> {
        let sock = UdpSocket::bind((Ipv4Addr::UNSPECIFIED, PORT))?;
        sock.join_multicast_v4(&GROUP, &self.ip)?;
        sock.set_multicast_ttl_v4(255)?;
        sock.set_multicast_loop_v4(false)?;
        sock.set_read_timeout(Some(Duration::from_millis(500)))?;
        let group = SocketAddr::V4(SocketAddrV4::new(GROUP, PORT));
        let (mut next, mut buf) = (Instant::now(), [0u8; 9000]);
        while !stop.load(Ordering::Relaxed) && Instant::now() < until {
            if Instant::now() >= next {
                if let Err(e) = sock.send_to(&self.packet(120, 0, None), group) {
                    crate::log(&format!("announce failed: {e}"));
                }
                next = Instant::now() + Duration::from_secs(5);
            }
            let Ok((n, from)) = sock.recv_from(&mut buf) else { continue };
            for q in parse_questions(&buf[..n]).iter().filter(|q| self.matches(q)) {
                crate::log(&format!("query from {from}: {} type {}", q.name, q.qtype));
                if from.port() != PORT {
                    let id = u16::from_be_bytes([buf[0], buf[1]]);
                    sock.send_to(&self.packet(10, id, Some(q)), from).ok();
                } else {
                    let to = if q.unicast { from } else { group };
                    sock.send_to(&self.packet(120, 0, None), to).ok();
                }
            }
        }
        sock.send_to(&self.packet(0, 0, None), group).ok(); // goodbye
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_url_without_padding() {
        assert_eq!(b64url(b"f"), "Zg");
        assert_eq!(b64url(b"fo"), "Zm8");
        assert_eq!(b64url(b"foo"), "Zm9v");
        assert_eq!(b64url(&[0xFB, 0xFF]), "-_8");
    }

    #[test]
    fn endpoint_layout() {
        let e = endpoint_info(&[7; 16], "Kindle");
        assert_eq!((e[0], e[17], &e[18..]), (4, 6, &b"Kindle"[..]));
        assert_eq!(instance_name(b"ABCD").len(), 14);
    }

    #[test]
    fn questions_with_compression_and_garbage() {
        let mut p = vec![0, 0, 0, 0, 0, 2, 0, 0, 0, 0, 0, 0];
        put_name(&mut p, SERVICE);
        p.extend_from_slice(&[0, 12, 0x80, 1]);
        p.extend_from_slice(&[0xC0, 12, 0, 255, 0, 1]);
        let q = parse_questions(&p);
        assert_eq!(q.len(), 2);
        assert_eq!((q[0].name.as_str(), q[0].qtype, q[0].unicast), (SERVICE, 12, true));
        assert_eq!((q[1].name.as_str(), q[1].qtype, q[1].unicast), (SERVICE, 255, false));
        // self-referencing pointer and truncation must not hang or panic
        assert!(parse_questions(&[0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0xC0, 12]).is_empty());
        for n in 0..p.len() {
            parse_questions(&p[..n]);
        }
    }
}
