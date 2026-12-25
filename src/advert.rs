//! What a Quick Share receiver says over Bluetooth LE.
//!
//! The full advertisement (with our name) does not fit a 31-byte packet, so we
//! broadcast Google's 17-byte "advertisement header" and phones that care
//! connect and read the full one from GATT slot 0.

const SERVICE_ID: &[u8] = b"NearbySharing";
/// First 3 bytes of SHA-256("NearbySharing").
pub const SERVICE_HASH: [u8; 3] = [0xFC, 0x9F, 0x5E];

/// version 2 (3 bits) | extended advertising (1) | slot count (4), bloom filter
/// of service ids (10), hash that changes when a slot changes (4), L2CAP PSM (2).
pub fn header(hash: [u8; 4]) -> [u8; 17] {
    let mut out = [0; 17];
    out[0] = 2 << 5 | 1;
    let h = murmur3_x64(SERVICE_ID);
    let (h1, h2) = (h as i32, (h >> 32) as i32);
    for i in 1..=5i32 {
        let mut v = h1.wrapping_add(i.wrapping_mul(h2));
        if v < 0 {
            v = !v;
        }
        let bit = v as usize % 80;
        out[1 + bit / 8] |= 1 << (bit % 8);
    }
    out[11..15].copy_from_slice(&hash);
    out
}

/// The advertisement served from slot 0.
pub fn slot(endpoint_id: [u8; 4], endpoint_info: &[u8], token: [u8; 2]) -> Vec<u8> {
    let mut inner = vec![0x23]; // version 1, point-to-point
    inner.extend(SERVICE_HASH);
    inner.extend(endpoint_id);
    inner.push(endpoint_info.len() as u8);
    inner.extend(endpoint_info);
    inner.extend([0; 6]); // Bluetooth Classic address: none
    inner.extend([0; 2]); // no ultra-wideband address, no extra flags

    let mut out = vec![0x48]; // version 2, socket version 2, not "fast"
    out.extend(SERVICE_HASH);
    out.extend((inner.len() as u32).to_be_bytes());
    out.extend(inner);
    out.extend(token);
    out
}

/// Low 64 bits of MurmurHash3 x64-128 with seed 0. Input shorter than 16 bytes.
fn murmur3_x64(s: &[u8]) -> u64 {
    assert!(s.len() < 16);
    const C1: u64 = 0x87c3_7b91_1142_53d5;
    const C2: u64 = 0x4cf5_ad43_2745_937f;
    fn mix(mut k: u64) -> u64 {
        k = (k ^ k >> 33).wrapping_mul(0xff51_afd7_ed55_8ccd);
        k = (k ^ k >> 33).wrapping_mul(0xc4ce_b9fe_1a85_ec53);
        k ^ k >> 33
    }
    let mut b = [0u8; 16];
    b[..s.len()].copy_from_slice(s);
    let k1 = u64::from_le_bytes(b[..8].try_into().unwrap());
    let k2 = u64::from_le_bytes(b[8..].try_into().unwrap());
    let len = s.len() as u64;
    let mut h1 = k1.wrapping_mul(C1).rotate_left(31).wrapping_mul(C2) ^ len;
    let mut h2 = k2.wrapping_mul(C2).rotate_left(33).wrapping_mul(C1) ^ len;
    h1 = h1.wrapping_add(h2);
    h2 = h2.wrapping_add(h1);
    mix(h1).wrapping_add(mix(h2))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn murmur_matches_reference() {
        assert_eq!(murmur3_x64(b"hello"), 0xcbd8_a7b3_41bd_9b02);
        assert_eq!(murmur3_x64(b""), 0);
    }

    #[test]
    fn layouts() {
        let h = header([1, 2, 3, 4]);
        assert_eq!(h[0], 0x41);
        let bits: u32 = h[1..11].iter().map(|b| b.count_ones()).sum();
        assert!((1..=5).contains(&bits));
        assert_eq!(&h[11..], &[1, 2, 3, 4, 0, 0]);
        let s = slot(*b"ABCD", &[7; 24], [8, 9]);
        assert_eq!(s.len(), 1 + 3 + 4 + (1 + 3 + 4 + 1 + 24 + 8) + 2);
        assert_eq!(u32::from_be_bytes(s[4..8].try_into().unwrap()) as usize, s.len() - 10);
    }
}
