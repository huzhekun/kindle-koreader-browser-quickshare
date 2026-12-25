"""Query the Kindle over mDNS and TCP the way a phone would."""
import base64, socket, struct, sys, time
SERVICE = "_FC9F5ED42C8A._tcp.local"
me, kindle = sys.argv[1], sys.argv[2]
q = struct.pack(">6H", 0x1234, 0, 1, 0, 0, 0) + b"".join(bytes([len(l)]) + l.encode() for l in SERVICE.split(".")) + b"\0" + struct.pack(">2H", 12, 1)
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(me))
s.bind((me, 0)); s.settimeout(1.5)
def name(p, at):
    out, end = [], None
    while p[at]:
        if p[at] & 0xC0 == 0xC0:
            end = end or at + 2; at = (p[at] & 0x3F) << 8 | p[at + 1]; continue
        out.append(p[at + 1:at + 1 + p[at]].decode()); at += 1 + p[at]
    return ".".join(out), end or at + 1
hits = 0
for dest in ("224.0.0.251",) * 5 + (kindle,):
    t = time.time(); s.sendto(q, (dest, 5353))
    try:
        while True:
            p, a = s.recvfrom(9000)
            if a[0] == kindle: break
    except socket.timeout:
        print(dest, "no answer"); continue
    hits += 1; print(dest, f"answered in {1000 * (time.time() - t):.0f} ms")
    if hits > 1: continue
    qd, an = struct.unpack(">2H", p[4:8]); at = 12
    for _ in range(qd): at = name(p, at)[1] + 4
    for _ in range(an):
        n, at = name(p, at); ty, _, ttl, ln = struct.unpack(">2HIH", p[at:at + 10]); at += 10; d = p[at:at + ln]
        if ty == 33: print("  SRV port", struct.unpack(">H", d[4:6])[0], "host", name(p, at + 6)[0])
        elif ty == 1: print("  A", socket.inet_ntoa(d))
        elif ty == 12: print("  PTR", name(p, at)[0])
        elif ty == 16:
            raw = base64.urlsafe_b64decode(d[3:] + b"=" * (-len(d[3:]) % 4)); print("  TXT flags", raw[0], "name", raw[18:18 + raw[17]].decode())
        at += ln
c = socket.create_connection((kindle, 47800), 4); c.sendall(struct.pack(">I", 5) + b"hello"); time.sleep(.5); print("TCP connect ok")
