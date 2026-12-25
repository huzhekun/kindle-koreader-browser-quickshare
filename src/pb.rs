//! Just enough protobuf for Quick Share: varint and length-delimited fields.

#[derive(Default, Clone)]
pub struct Out(pub Vec<u8>);

impl Out {
    fn varint(&mut self, mut v: u64) {
        while v > 0x7f {
            self.0.push(v as u8 | 0x80);
            v >>= 7;
        }
        self.0.push(v as u8);
    }
    pub fn int(mut self, field: u32, v: u64) -> Self {
        self.varint(u64::from(field) << 3);
        self.varint(v);
        self
    }
    pub fn bytes(mut self, field: u32, v: &[u8]) -> Self {
        self.varint(u64::from(field) << 3 | 2);
        self.varint(v.len() as u64);
        self.0.extend(v);
        self
    }
    pub fn msg(self, field: u32, m: Out) -> Self {
        self.bytes(field, &m.0)
    }
}

pub fn out() -> Out {
    Out::default()
}

enum Val<'a> {
    Int(u64),
    Bytes(&'a [u8]),
}

/// A parsed message. Missing or mistyped fields read as `None`.
pub struct Msg<'a>(Vec<(u64, Val<'a>)>);

fn varint(b: &mut &[u8]) -> Option<u64> {
    let mut v = 0;
    for i in 0..10 {
        let (&x, rest) = b.split_first()?;
        *b = rest;
        if i == 9 && x > 1 {
            return None; // more than 64 bits
        }
        v |= u64::from(x & 0x7f) << (7 * i);
        if x & 0x80 == 0 {
            return Some(v);
        }
    }
    None
}

fn take<'a>(b: &mut &'a [u8], n: u64) -> Option<&'a [u8]> {
    let (head, rest) = b.split_at_checked(usize::try_from(n).ok()?)?;
    *b = rest;
    Some(head)
}

impl<'a> Msg<'a> {
    pub fn parse(mut b: &'a [u8]) -> Option<Self> {
        let mut fields = vec![];
        while !b.is_empty() {
            let key = varint(&mut b)?;
            let val = match key & 7 {
                0 => Val::Int(varint(&mut b)?),
                1 => Val::Bytes(take(&mut b, 8)?),
                2 => {
                    let n = varint(&mut b)?;
                    Val::Bytes(take(&mut b, n)?)
                }
                5 => Val::Bytes(take(&mut b, 4)?),
                _ => return None,
            };
            fields.push((key >> 3, val));
        }
        Some(Msg(fields))
    }
    pub fn int(&self, field: u64) -> Option<u64> {
        self.0.iter().rev().find_map(|(f, v)| match v {
            Val::Int(i) if *f == field => Some(*i),
            _ => None,
        })
    }
    pub fn all(&self, field: u64) -> impl Iterator<Item = &'a [u8]> + '_ {
        self.0.iter().filter_map(move |(f, v)| match v {
            Val::Bytes(b) if *f == field => Some(*b),
            _ => None,
        })
    }
    pub fn bytes(&self, field: u64) -> Option<&'a [u8]> {
        self.all(field).last()
    }
    pub fn text(&self, field: u64) -> Option<String> {
        self.bytes(field).map(|b| String::from_utf8_lossy(b).into_owned())
    }
    pub fn msg(&self, field: u64) -> Option<Msg<'a>> {
        Msg::parse(self.bytes(field)?)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_and_bad_input() {
        let m = out().int(1, 300).int(3, u64::MAX).msg(2, out().bytes(20, b"hi")).0;
        assert_eq!(m[..3], [0x08, 0xAC, 0x02]);
        let p = Msg::parse(&m).unwrap();
        assert_eq!((p.int(1), p.int(3), p.int(2)), (Some(300), Some(u64::MAX), None));
        assert_eq!(p.msg(2).unwrap().text(20).unwrap(), "hi");
        for n in [1, 2, m.len() - 1] {
            assert!(Msg::parse(&m[..n]).is_none());
        }
        assert!(Msg::parse(&[0x0a, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01]).is_none());
        assert!(Msg::parse(&[8, 255, 255, 255, 255, 255, 255, 255, 255, 255, 2]).is_none());
        assert_eq!(Msg::parse(&out().int(1, u64::MAX).0).unwrap().int(1), Some(u64::MAX));
    }
}
