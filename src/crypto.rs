//! UKEY2 key agreement (P-256) and the AES-256-CBC + HMAC-SHA256 message layer.
use crate::pb::{out, Msg};
use crate::random;
use aes::Aes256;
use cbc::cipher::{block_padding::Pkcs7, BlockDecryptMut, BlockEncryptMut, KeyIvInit};
use hkdf::Hkdf;
use hmac::{Hmac, Mac};
use p256::elliptic_curve::sec1::ToEncodedPoint;
use p256::{EncodedPoint, PublicKey, SecretKey};
use sha2::{Digest, Sha256};

type Res<T> = Result<T, String>;

pub struct Keys {
    enc: [u8; 32],
    sign: [u8; 32],
    dec: [u8; 32],
    verify: [u8; 32],
    sent: u64,
    received: u64,
    /// The four digits the phone shows for this connection.
    pub pin: String,
}

pub fn keypair() -> Res<SecretKey> {
    // A random scalar is out of range with probability around 2^-32.
    for _ in 0..4 {
        if let Ok(k) = SecretKey::from_slice(&random::<32>().map_err(|e| e.to_string())?) {
            return Ok(k);
        }
    }
    Err("no key".into())
}

/// A serialized `GenericPublicKey`; coordinates are signed big-endian integers.
pub fn encode_public(key: &SecretKey) -> Vec<u8> {
    let point = key.public_key().to_encoded_point(false);
    let signed = |b: &[u8]| [&[0], b].concat();
    let ec = out().bytes(1, &signed(point.x().unwrap())).bytes(2, &signed(point.y().unwrap()));
    out().int(1, 1).msg(2, ec).0
}

pub fn decode_public(generic: &[u8]) -> Option<PublicKey> {
    let ec = Msg::parse(generic)?.msg(2)?;
    let mut sec1 = [0u8; 65];
    sec1[0] = 4;
    for (field, at) in [(1, 1), (2, 33)] {
        let v = ec.bytes(field)?;
        let v = &v[v.iter().position(|&b| b != 0)?..];
        let start = 32usize.checked_sub(v.len())?;
        sec1[at + start..at + 32].copy_from_slice(v);
    }
    PublicKey::from_sec1_bytes(EncodedPoint::from_bytes(sec1).ok()?.as_bytes()).ok()
}

fn hkdf(salt: &[u8], ikm: &[u8], info: &[u8]) -> [u8; 32] {
    let mut o = [0; 32];
    Hkdf::<Sha256>::new(Some(salt), ikm).expand(info, &mut o).expect("32 bytes is a valid length");
    o
}

fn pin(auth: &[u8]) -> String {
    let (mut hash, mut mult) = (0i32, 1i32);
    for &b in auth {
        hash = (hash + i32::from(b as i8) * mult) % 9973;
        mult = mult * 31 % 9973;
    }
    format!("{:04}", hash.abs())
}

impl Keys {
    pub fn derive(mine: &SecretKey, peer: &PublicKey, client_init: &[u8], server_init: &[u8], server: bool) -> Self {
        let shared = p256::ecdh::diffie_hellman(mine.to_nonzero_scalar(), peer.as_affine());
        let secret = Sha256::digest(shared.raw_secret_bytes());
        let info = [client_init, server_init].concat();
        let next = hkdf(b"UKEY2 v1 next", &secret, &info);
        let d2d = |who: &[u8]| hkdf(&Sha256::digest(b"D2D"), &next, who);
        let salt = Sha256::digest(b"SecureMessage");
        let (mut us, mut them) = (d2d(b"client"), d2d(b"server"));
        if server {
            std::mem::swap(&mut us, &mut them);
        }
        Keys {
            enc: hkdf(&salt, &us, b"ENC:2"),
            sign: hkdf(&salt, &us, b"SIG:1"),
            dec: hkdf(&salt, &them, b"ENC:2"),
            verify: hkdf(&salt, &them, b"SIG:1"),
            sent: 0,
            received: 0,
            pin: pin(&hkdf(b"UKEY2 v1 auth", &secret, &info)),
        }
    }

    pub fn seal(&mut self, message: &[u8]) -> Res<Vec<u8>> {
        self.sent += 1;
        let iv: [u8; 16] = random().map_err(|e| e.to_string())?;
        let plain = out().bytes(1, message).int(2, self.sent).0;
        let body = cbc::Encryptor::<Aes256>::new(&self.enc.into(), &iv.into()).encrypt_padded_vec_mut::<Pkcs7>(&plain);
        let header = out().int(1, 1).int(2, 2).bytes(5, &iv).msg(6, out().int(1, 13).int(2, 1));
        let signed = out().msg(1, header).bytes(2, &body).0;
        let mut mac = Hmac::<Sha256>::new_from_slice(&self.sign).expect("any key length works");
        mac.update(&signed);
        Ok(out().bytes(1, &signed).bytes(2, &mac.finalize().into_bytes()).0)
    }

    pub fn open(&mut self, frame: &[u8]) -> Res<Vec<u8>> {
        let bad = "malformed encrypted message";
        let m = Msg::parse(frame).ok_or(bad)?;
        let signed = m.bytes(1).ok_or(bad)?;
        let mut mac = Hmac::<Sha256>::new_from_slice(&self.verify).expect("any key length works");
        mac.update(signed);
        mac.verify_slice(m.bytes(2).ok_or(bad)?).map_err(|_| "wrong signature")?;
        let hb = Msg::parse(signed).ok_or(bad)?;
        let header = hb.msg(1).ok_or(bad)?;
        if (header.int(1), header.int(2)) != (Some(1), Some(2)) {
            return Err("unexpected encryption scheme".into());
        }
        let iv: [u8; 16] = header.bytes(5).and_then(|b| b.try_into().ok()).ok_or(bad)?;
        let plain = cbc::Decryptor::<Aes256>::new(&self.dec.into(), &iv.into())
            .decrypt_padded_vec_mut::<Pkcs7>(hb.bytes(2).ok_or(bad)?)
            .map_err(|_| "wrong padding")?;
        let d2d = Msg::parse(&plain).ok_or(bad)?;
        self.received += 1;
        if d2d.int(2) != Some(self.received) {
            return Err(format!("message {:?} arrived, expected {}", d2d.int(2), self.received));
        }
        Ok(d2d.bytes(1).ok_or(bad)?.to_vec())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn both_sides_agree_and_reject_changes() {
        for _ in 0..20 {
            let (a, b) = (keypair().unwrap(), keypair().unwrap());
            let (pa, pb) = (decode_public(&encode_public(&a)).unwrap(), decode_public(&encode_public(&b)).unwrap());
            let mut client = Keys::derive(&a, &pb, b"ci", b"si", false);
            let mut server = Keys::derive(&b, &pa, b"ci", b"si", true);
            assert_eq!(client.pin, server.pin);
            let mut changed = client.seal(b"hello").unwrap();
            let sealed = changed.clone();
            changed[20] ^= 1;
            assert_eq!(server.open(&changed).unwrap_err(), "wrong signature");
            assert_eq!(server.open(&sealed).unwrap(), b"hello");
            assert!(server.open(&sealed).is_err(), "replay accepted");
        }
    }

    #[test]
    fn rejects_point_off_curve() {
        let ec = out().bytes(1, &[1]).bytes(2, &[1]);
        assert!(decode_public(&out().int(1, 1).msg(2, ec).0).is_none());
    }
}
