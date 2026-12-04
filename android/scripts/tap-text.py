#!/usr/bin/env python3
"""Tap the first on-screen element whose text or content-description contains TEXT.
Usage: tap-text.py <port> <text>   |   tap-text.py <port> --dump   (list visible labels)"""
import os, re, subprocess, sys, xml.etree.ElementTree as ET

adb = os.path.expanduser("~/Library/Android/sdk/platform-tools/adb")
port, query = sys.argv[1], sys.argv[2]
serial = f"emulator-{port}" if port.isdigit() else port
subprocess.run([adb, "-s", serial, "shell", "uiautomator", "dump", "/sdcard/ui.xml"], capture_output=True)
xml = subprocess.run([adb, "-s", serial, "shell", "cat", "/sdcard/ui.xml"], capture_output=True, text=True).stdout
root = ET.fromstring(xml[xml.index("<"):])
nodes = []
for n in root.iter("node"):
    label = (n.get("text") or "") + " | " + (n.get("content-desc") or "")
    m = re.match(r"\[(\d+),(\d+)\]\[(\d+),(\d+)\]", n.get("bounds", ""))
    if m and label.strip(" |"):
        x1, y1, x2, y2 = map(int, m.groups())
        nodes.append((label, (x1 + x2) // 2, (y1 + y2) // 2))
if query == "--dump":
    for label, x, y in nodes:
        print(f"{x},{y}\t{label}")
    sys.exit(0)
for label, x, y in nodes:
    if query.lower() in label.lower():
        subprocess.run([adb, "-s", serial, "shell", "input", "tap", str(x), str(y)])
        print(f"tapped {label!r} at {x},{y}")
        sys.exit(0)
print(f"not found: {query}", file=sys.stderr)
sys.exit(1)
