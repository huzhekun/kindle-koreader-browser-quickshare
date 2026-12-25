//! Quick Share's Bluetooth LE socket: "weave" packets carrying messages that
//! hold the same `[length(4)][frame]` stream as TCP.
use crate::advert::SERVICE_HASH;

/// Longest frame accepted from a phone, over any transport.
pub const MAX_FRAME: usize = 2 * 1024 * 1024;
/// Frames in one push. Phones put one in each message.
const MAX_FRAMES: usize = 256;

#[derive(Debug, PartialEq)]
pub enum Input {
    /// The phone wants a (new) socket: answer with `Weave::confirm`.
    Connect,
    Frames(Vec<Vec<u8>>),
    Closed(&'static str),
}

/// Splits a byte stream into length-prefixed frames.
#[derive(Default)]
pub struct Framer(Vec<u8>);

impl Framer {
    pub fn push(&mut self, data: &[u8]) -> Result<Vec<Vec<u8>>, &'static str> {
        self.0.extend(data);
        let (mut frames, mut used) = (vec![], 0);
        while let Some((len, rest)) = self.0[used..].split_first_chunk::<4>() {
            let len = u32::from_be_bytes(*len) as usize;
            if len == 0 || len > MAX_FRAME {
                return Err("bad frame size");
            }
            let Some(frame) = rest.get(..len) else { break };
            if frames.len() == MAX_FRAMES {
                return Err("too many frames");
            }
            frames.push(frame.to_vec());
            used += 4 + len;
        }
        self.0.drain(..used);
        Ok(frames)
    }
}

pub struct Weave {
    packet: usize,
    counter: u8,
    message: Vec<u8>,
    framer: Framer,
}

impl Weave {
    pub fn new() -> Self {
        Weave { packet: 20, counter: 1, message: vec![], framer: Framer::default() }
    }

    /// Handles one packet written by the phone. `limit` is the largest packet we can send.
    pub fn receive(&mut self, p: &[u8], limit: usize) -> Input {
        let Some((&header, body)) = p.split_first() else { return Input::Frames(vec![]) };
        if header & 0x80 != 0 {
            return match header & 0x0f {
                0 => {
                    let asked = body.get(4..6).map_or(0, |b| u16::from_be_bytes([b[0], b[1]]) as usize);
                    // 0 means "whatever the link allows".
                    let asked = if asked == 0 { limit } else { asked };
                    *self = Weave { packet: asked.min(limit).max(20), ..Weave::new() };
                    Input::Connect
                }
                2 => Input::Closed("the phone reported a socket error"),
                _ => Input::Frames(vec![]),
            };
        }
        if header & 0x08 != 0 {
            self.message.clear();
        }
        self.message.extend(body);
        if self.message.len() > MAX_FRAME + 16 {
            return Input::Closed("message too large");
        }
        if header & 0x04 == 0 {
            return Input::Frames(vec![]);
        }
        let message = std::mem::take(&mut self.message);
        match message.split_at_checked(3) {
            Some((h, data)) if h == SERVICE_HASH => match self.framer.push(data) {
                Ok(frames) => Input::Frames(frames),
                Err(e) => Input::Closed(e),
            },
            // Socket control: 08 01 introduction, 08 02 disconnection.
            Some(([0, 0, 0], [8, 2, ..])) => Input::Closed("the phone closed the socket"),
            _ => Input::Frames(vec![]),
        }
    }

    pub fn confirm(&self) -> Vec<u8> {
        let size = (self.packet as u16).to_be_bytes();
        vec![0x81, 0, 1, size[0], size[1]]
    }

    pub fn packets(&mut self, frame: &[u8]) -> Vec<Vec<u8>> {
        let message = [&SERVICE_HASH[..], &(frame.len() as u32).to_be_bytes(), frame].concat();
        let chunks = message.chunks(self.packet - 1);
        let last = chunks.len() - 1;
        let mut packets = vec![];
        for (i, chunk) in chunks.enumerate() {
            let flags = if i == 0 { 8 } else { 0 } | if i == last { 4 } else { 0 };
            packets.push([&[(self.counter & 7) << 4 | flags], chunk].concat());
            self.counter = self.counter.wrapping_add(1);
        }
        packets
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn socket() {
        let mut us = Weave::new();
        // Exactly what the Pixel sent.
        assert_eq!(us.receive(&[0x80, 0, 1, 0, 1, 1, 0xfd], 509), Input::Connect);
        assert_eq!(us.confirm(), [0x81, 0, 1, 1, 0xfd]);
        assert_eq!(us.receive(&[0x92], 509), Input::Closed("the phone reported a socket error"));

        let frame: Vec<u8> = (0..1200).map(|i| i as u8).collect();
        let packets = us.packets(&frame);
        assert_eq!(packets.iter().map(|p| p[0]).collect::<Vec<_>>(), [0x18, 0x20, 0x34]);
        assert!(packets.iter().all(|p| p.len() <= 509));
        let mut them = Weave::new();
        for p in &packets[..2] {
            assert_eq!(them.receive(p, 509), Input::Frames(vec![]));
        }
        assert_eq!(them.receive(&packets[2], 509), Input::Frames(vec![frame]));
        assert_eq!(them.receive(&[0x1c, 0, 0, 0, 8, 1], 509), Input::Frames(vec![]));
        assert!(matches!(them.receive(&[0x1c, 0, 0, 0, 8, 2], 509), Input::Closed(_)));
        assert!(matches!(them.receive(&[0x1c, 0xfc, 0x9f, 0x5e, 255, 0, 0, 0], 509), Input::Closed(_)));
    }

    #[test]
    fn frames_split_anywhere() {
        let mut f = Framer::default();
        assert!(f.push(&[0, 0]).unwrap().is_empty());
        assert_eq!(f.push(&[0, 2, 7, 8, 0, 0, 0, 1]).unwrap(), [vec![7, 8]]);
        assert_eq!(f.push(&[9]).unwrap(), [vec![9]]);
        assert!(f.push(&[0; 4]).is_err(), "empty frame");
        assert!(Framer::default().push(&[0, 0, 0, 1, 7].repeat(300)).is_err(), "many tiny frames");
        let mut f = Framer::default();
        let mut data = [0, 0, 0, 1, 7].repeat(MAX_FRAMES);
        data.extend([0, 0, 0, 1]);
        assert_eq!(f.push(&data).unwrap().len(), MAX_FRAMES);
        assert_eq!(f.push(&[8]).unwrap(), [vec![8]]);
        assert!(Framer::default().push(&[255; 4]).is_err(), "huge frame");
    }
}
