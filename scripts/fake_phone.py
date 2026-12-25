"""Plays the phone's side of Quick Share against our receiver, for testing.
Written from Google's message definitions, not from the Rust code.

  python fake_phone.py PBDIR tcp:HOST:PORT --link URL | --text TEXT | --file PATH ...
  python fake_phone.py PBDIR ble --file PATH [--send-after-refusal]

PBDIR holds the Python modules protoc generates from NearDrop's ProtobufSource."""
import argparse, asyncio, hashlib, os, struct, sys, time
from cryptography.hazmat.primitives import hashes, hmac, padding
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes
from cryptography.hazmat.primitives.kdf.hkdf import HKDF

ap = argparse.ArgumentParser()
ap.add_argument("pbdir"); ap.add_argument("where")
items = ap.add_mutually_exclusive_group(required=True)
items.add_argument("--link"); items.add_argument("--text")
items.add_argument("--file", nargs="+", action="extend")
ap.add_argument("--name")
ap.add_argument("--send-after-refusal", action="store_true", help="expect REJECT and still send the files")
ap.add_argument("--chunk", type=int, default=32768)
a = ap.parse_args()
if a.chunk <= 0: ap.error("--chunk must be positive")
if a.name and len(a.file or []) != 1: ap.error("--name requires exactly one file")
if a.send_after_refusal and not a.file: ap.error("--send-after-refusal requires --file")
sys.path.append(a.pbdir)
import ukey_pb2 as uk, securemessage_pb2 as sm, securegcm_pb2 as gcm
import device_to_device_messages_pb2 as d2d, offline_wire_formats_pb2 as ow, wire_format_pb2 as wf

F, S = ow.V1Frame, wf.V1Frame

def hkdf(salt, ikm, info): return HKDF(hashes.SHA256(), 32, salt, info).derive(ikm)
def signed(n): return n.to_bytes(n.bit_length() // 8 + 1, "big")

class Tcp:
    async def open(self):
        _, host, port = a.where.split(":")
        self.r, self.w = await asyncio.open_connection(host, int(port))
    async def send(self, f): self.w.write(struct.pack(">I", len(f)) + f); await self.w.drain()
    async def recv(self): return await self.r.readexactly(struct.unpack(">I", await self.r.readexactly(4))[0])
    async def close(self): self.w.close()

class Ble:
    HASH = bytes.fromhex("fc9f5e")
    U = "00000100-0004-1000-8000-001a1100010"
    async def open(self):
        from bleak import BleakClient, BleakScanner
        fef3 = "0000fef3-0000-1000-8000-00805f9b34fb"
        def ours(d, adv):
            v = adv.service_data.get(fef3); return v and len(v) == 17 and v[0] == 0x41 and v[15:] == b"\0\0"
        dev = await BleakScanner.find_device_by_filter(ours, timeout=45)
        if not dev: sys.exit("FAIL: not found")
        self.c = BleakClient(dev, timeout=20, winrt={"use_cached_services": False}); await self.c.connect()
        self.n, self.msg, self.q, self.packets = 0, b"", asyncio.Queue(), asyncio.Queue()
        await self.c.start_notify(self.U + "2", lambda _, d: self.packets.put_nowait(bytes(d)), force_indicate=True)
        await self.c.write_gatt_char(self.U + "1", bytes.fromhex("800001000101fd"), response=True)
        p = await asyncio.wait_for(self.packets.get(), 5)
        assert p[:3] == b"\x81\0\1", p.hex()
        self.size = struct.unpack(">H", p[3:5])[0]; self.expect = 1
        print("socket open, packet size", self.size, flush=True)
        await self._message(b"\0\0\0" + bytes.fromhex("0801"))
    async def _message(self, m):
        parts = [m[i:i + self.size - 1] for i in range(0, len(m), self.size - 1)]
        for i, p in enumerate(parts):
            self.n += 1
            h = (self.n & 7) << 4 | (8 if i == 0 else 0) | (4 if i == len(parts) - 1 else 0)
            await self.c.write_gatt_char(self.U + "1", bytes([h]) + p, response=True)
    async def send(self, f): await self._message(self.HASH + struct.pack(">I", len(f)) + f)
    async def recv(self):
        while True:
            p = await self.packets.get()
            assert not p[0] & 0x80, "control packet " + p.hex()
            assert p[0] >> 4 == self.expect & 7, f"packet counter {p[0] >> 4}, expected {self.expect & 7}"
            self.expect += 1
            if p[0] & 8: self.msg = b""
            self.msg += p[1:]
            if p[0] & 4:
                m = self.msg
                assert m[:3] == self.HASH and struct.unpack(">I", m[3:7])[0] == len(m) - 7
                return m[7:]
    async def close(self): await self.c.disconnect()

def frame(kind, **kw):
    f = ow.OfflineFrame(version=1); f.v1.type = kind
    for k, v in kw.items(): getattr(f.v1, k).CopyFrom(v)
    return f

class Phone:
    def __init__(self, t): self.t, self.tx, self.rx, self.bufs = t, 0, 0, {}
    async def connect(self):
        t = self.t
        req = ow.ConnectionRequestFrame(endpoint_id="PHNE", endpoint_name="Test", endpoint_info=b"\x02" + os.urandom(16) + b"\x04Test", mediums=[4, 5])
        await t.send(frame(F.CONNECTION_REQUEST, connection_request=req).SerializeToString())
        key = ec.generate_private_key(ec.SECP256R1()); n = key.public_key().public_numbers()
        gp = sm.GenericPublicKey(type=1); gp.ec_p256_public_key.x = signed(n.x); gp.ec_p256_public_key.y = signed(n.y)
        fin = uk.Ukey2Message(message_type=4, message_data=uk.Ukey2ClientFinished(public_key=gp.SerializeToString()).SerializeToString()).SerializeToString()
        ci = uk.Ukey2ClientInit(version=1, random=os.urandom(32), next_protocol="AES_256_CBC-HMAC_SHA256")
        ci.cipher_commitments.add(handshake_cipher=100, commitment=hashlib.sha512(fin).digest())
        init = uk.Ukey2Message(message_type=2, message_data=ci.SerializeToString()).SerializeToString()
        await t.send(init)
        si_raw = await t.recv(); m = uk.Ukey2Message.FromString(si_raw); assert m.message_type == 3, m
        si = uk.Ukey2ServerInit.FromString(m.message_data); assert (si.version, len(si.random), si.handshake_cipher) == (1, 32, 100)
        pk = sm.GenericPublicKey.FromString(si.public_key).ec_p256_public_key
        peer = ec.EllipticCurvePublicNumbers(int.from_bytes(pk.x, "big", signed=True), int.from_bytes(pk.y, "big", signed=True), ec.SECP256R1()).public_key()
        await t.send(fin)
        secret = hashlib.sha256(key.exchange(ec.ECDH(), peer)).digest()
        auth, nxt = (hkdf(s, secret, init + si_raw) for s in (b"UKEY2 v1 auth", b"UKEY2 v1 next"))
        c, s = (hkdf(hashlib.sha256(b"D2D").digest(), nxt, w) for w in (b"client", b"server"))
        salt = hashlib.sha256(b"SecureMessage").digest()
        self.enc, self.sig, self.dec, self.ver = hkdf(salt, c, b"ENC:2"), hkdf(salt, c, b"SIG:1"), hkdf(salt, s, b"ENC:2"), hkdf(salt, s, b"SIG:1")
        h, k = 0, 1
        for b in auth:
            v = h + (b - 256 if b > 127 else b) * k; h = abs(v) % 9973 * (1 if v >= 0 else -1); k = k * 31 % 9973
        print(f"PIN {abs(h):04d}", flush=True)
        await t.send(frame(F.CONNECTION_RESPONSE, connection_response=ow.ConnectionResponseFrame(response=1)).SerializeToString())
        r = ow.OfflineFrame.FromString(await t.recv()); assert r.v1.connection_response.response == 1, r
    async def send(self, f):
        self.tx += 1
        p = padding.PKCS7(128).padder(); iv = os.urandom(16)
        plain = d2d.DeviceToDeviceMessage(message=f.SerializeToString(), sequence_number=self.tx).SerializeToString()
        e = Cipher(algorithms.AES(self.enc), modes.CBC(iv)).encryptor()
        hb = sm.HeaderAndBody(body=e.update(p.update(plain) + p.finalize()) + e.finalize())
        hb.header.signature_scheme = 1; hb.header.encryption_scheme = 2; hb.header.iv = iv
        hb.header.public_metadata = gcm.GcmMetadata(type=13, version=1).SerializeToString()
        raw = hb.SerializeToString(); m = hmac.HMAC(self.sig, hashes.SHA256()); m.update(raw)
        await self.t.send(sm.SecureMessage(header_and_body=raw, signature=m.finalize()).SerializeToString())
    async def recv(self):
        s = sm.SecureMessage.FromString(await asyncio.wait_for(self.t.recv(), 30))
        m = hmac.HMAC(self.ver, hashes.SHA256()); m.update(s.header_and_body); m.verify(s.signature)
        hb = sm.HeaderAndBody.FromString(s.header_and_body)
        md = gcm.GcmMetadata.FromString(hb.header.public_metadata); assert (md.type, md.version) == (13, 1)
        x = Cipher(algorithms.AES(self.dec), modes.CBC(hb.header.iv)).decryptor(); u = padding.PKCS7(128).unpadder()
        p = d2d.DeviceToDeviceMessage.FromString(u.update(x.update(hb.body) + x.finalize()) + u.finalize())
        self.rx += 1; assert p.sequence_number == self.rx
        return ow.OfflineFrame.FromString(p.message).v1
    async def payload(self, pid, kind, data, chunk=1 << 30):
        for off in list(range(0, len(data), chunk)) + [None]:
            pt = ow.PayloadTransferFrame(packet_type=1)
            pt.payload_header.id = pid; pt.payload_header.type = kind; pt.payload_header.total_size = len(data)
            pt.payload_chunk.flags = int(off is None); pt.payload_chunk.offset = len(data) if off is None else off
            pt.payload_chunk.body = b"" if off is None else data[off:off + chunk]
            await self.send(frame(F.PAYLOAD_TRANSFER, payload_transfer=pt))
    async def share(self, kind, **kw):
        f = wf.Frame(version=1); f.v1.type = kind
        for k, v in kw.items(): getattr(f.v1, k).CopyFrom(v)
        await self.payload(int.from_bytes(os.urandom(7), "big"), 1, f.SerializeToString())
    async def next_share(self, want):
        while True:
            v = await self.recv()
            if v.type == F.DISCONNECTION: sys.exit("FAIL: disconnected before response")
            if v.type != F.PAYLOAD_TRANSFER: print("got frame type", v.type); continue
            h, c = v.payload_transfer.payload_header, v.payload_transfer.payload_chunk
            b = self.bufs.setdefault(h.id, bytearray()); assert c.offset == len(b); b += c.body
            if c.flags & 1:
                assert len(b) == h.total_size
                f = wf.Frame.FromString(bytes(b)).v1
                if f.type == want: return f

async def main():
    t = Ble() if a.where == "ble" else Tcp()
    t0 = time.time(); await t.open()
    try:
        p = Phone(t); await p.connect()
        await p.share(S.PAIRED_KEY_ENCRYPTION, paired_key_encryption=wf.PairedKeyEncryptionFrame(signed_data=os.urandom(72), secret_id_hash=os.urandom(6)))
        await p.next_share(S.PAIRED_KEY_ENCRYPTION)
        await p.share(S.PAIRED_KEY_RESULT, paired_key_result=wf.PairedKeyResultFrame(status=3))
        assert (await p.next_share(S.PAIRED_KEY_RESULT)).paired_key_result.status == 3
        await p.send(frame(F.KEEP_ALIVE, keep_alive=ow.KeepAliveFrame(ack=False, seq_num=7)))
        k = await p.recv(); assert k.keep_alive.ack and k.keep_alive.seq_num == 7
        intro = wf.IntroductionFrame(start_transfer=True); pid = -int.from_bytes(os.urandom(7), "big")
        payloads = []
        for i, path in enumerate(a.file or [], 1):
            with open(path, "rb") as f: data = f.read()
            intro.file_metadata.add(name=a.name or os.path.basename(path), type=5, payload_id=pid-i, size=len(data), mime_type="application/octet-stream", id=i)
            payloads.append((pid-i, 2, data))
        if not a.file:
            link = a.link is not None
            data = (a.link if link else a.text).encode()
            intro.text_metadata.add(text_title="A page" if link else "Text", type=2 if link else 1, payload_id=pid, size=len(data), id=1)
            payloads.append((pid, 1, data))
        await p.share(S.INTRODUCTION, introduction=intro)
        st = (await p.next_share(S.RESPONSE)).connection_response.status
        print("handshake took %.1f s, status %s" % (time.time() - t0, wf.ConnectionResponseFrame.Status.Name(st)), flush=True)
        expected = wf.ConnectionResponseFrame.REJECT if a.send_after_refusal else wf.ConnectionResponseFrame.ACCEPT
        if st != expected: sys.exit("FAIL: expected " + wf.ConnectionResponseFrame.Status.Name(expected))
        t1 = time.time()
        for ident, kind, data in payloads:
            await p.payload(ident, kind, data, a.chunk)
        while (v := await p.recv()).type != F.DISCONNECTION:
            if v.type != F.KEEP_ALIVE: sys.exit("FAIL: unexpected reply during transfer")
        dt = time.time() - t1
        size = sum(len(data) for _, _, data in payloads)
        print("sent %d bytes in %.1f s (%.1f KB/s)" % (size, dt, size / 1024 / max(dt, .001)))
        print("SENT AFTER REJECTION: check inbox" if a.send_after_refusal else "PASS")
    finally: await t.close()
asyncio.run(main())
