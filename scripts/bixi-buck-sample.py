#!/usr/bin/env python3
"""Sample signed net battery power without changing charger state."""
from pathlib import Path
import time

ROOT = Path("/sys/class/power_supply")

def sample(root=ROOT):
    cells = []
    for slot in (0, 1):
        node = root / f"bq27z561-{slot}"
        soc, uv, ua, temp = (int((node / key).read_text()) for key in
                             ("capacity", "voltage_now", "current_now", "temp"))
        if not (0 <= soc <= 100 and uv > 0):
            raise ValueError("invalid gauge reading")
        cells.append((f"{soc}% {uv/1000:.0f}mV {ua/1000:+.0f}mA {temp/10:.1f}C", uv*ua/1e12))
    usb = root / "xiaomi-mca-usb"
    online, vbus, icl = (int((usb / k).read_text()) for k in ("online", "voltage_now", "current_max"))
    print(f"USB={online} {vbus/1e6:.2f}V limit={icl/1000:.0f}mA | " + " | ".join(c[0] for c in cells), flush=True)
    return sum(c[1] for c in cells)

if __name__ == "__main__":
    readings = []
    for i in range(7):
        if i:
            time.sleep(10)
        try:
            readings.append(sample())
            print(f"Net {readings[-1]:+.2f} W", flush=True)
        except (ValueError, OSError) as exc:
            print(f"Skipped: {exc}", flush=True)
    if readings:
        print(f"Mean ({len(readings)}/7): {sum(readings)/len(readings):+.2f} W")
    else:
        raise SystemExit(1)
