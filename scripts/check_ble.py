"""Finds our Quick Share announcement over Bluetooth LE and reads slot 0, like a phone would.
Usage: python check_ble.py [seconds]   (needs: pip install bleak)"""
import asyncio, sys
from bleak import BleakScanner, BleakClient

FEF3 = "0000fef3-0000-1000-8000-00805f9b34fb"
SLOT0 = "00000000-0000-3000-8000-000000000000"
# Bloom filter for "NearbySharing" alone: only our receiver sends exactly this.
OURS = bytes.fromhex(sys.argv[2]) if len(sys.argv) > 2 else None

async def main():
    found = asyncio.get_running_loop().create_future(); seen = {}
    def on(dev, adv):
        d = adv.service_data.get(FEF3)
        if d is None or seen.get(dev.address) == d: return
        seen[dev.address] = d
        ours = len(d) == 17 and d[0] == 0x41 and d[15:] == b"\0\0" and (OURS is None or d[1:11] == OURS)
        print(f"{'OURS ' if ours else 'other'} rssi={adv.rssi} data={d.hex() if ours else str(len(d)) + ' bytes'}", flush=True)
        if ours and not found.done(): found.set_result(dev)
    async with BleakScanner(on):
        try: dev = await asyncio.wait_for(found, float(sys.argv[1]) if len(sys.argv) > 1 else 45)
        except asyncio.TimeoutError: print("NOT FOUND"); return 1
    c = BleakClient(dev, timeout=15, winrt={"use_cached_services": False})
    try: await c.connect()
    except Exception as e: print(f"FAIL: found, but connecting failed: {e!r}"); return 1
    try:
        for s in c.services:
            print("service", s.uuid, [(x.uuid, x.properties) for x in s.characteristics])
        v = bytes(await c.read_gatt_char(SLOT0))
    finally: await c.disconnect()
    print("slot0", v.hex())
    print("PASS: name found" if b"Kindle" in v else "FAIL: no name in slot 0")
    return 0 if b"Kindle" in v else 1
sys.exit(asyncio.run(main()))
