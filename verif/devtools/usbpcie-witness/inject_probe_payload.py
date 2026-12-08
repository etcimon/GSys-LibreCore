#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Inject the xhci witness probe into the hyp8 witness payload: extract the
# initramfs cpio from payload.bin, add the probe binary and an init hook,
# repack preserving the exact layout. Pure python; runs on the testharness.
# Usage: inject_probe_payload.py <payload.bin> <xhci_probe> <out.bin>
import sys, gzip, io, os, stat, time

NEWC = b"070701"

def scan_cpio(data):
    """find initramfs cpio region: scan for newc magic at 4-aligned offsets"""
    hits = []
    pos = 0
    while True:
        i = data.find(NEWC, pos)
        if i < 0 or len(hits) >= 8: break
        # validate: header fields must be hex ascii
        hdr = data[i:i+110]
        try:
            int(hdr[6:14], 16); int(hdr[14+6*8-8:14+6*8], 16)
        except Exception:
            pos = i + 1; continue
        hits.append(i)
        pos = i + 1
    return hits

def parse_newc(raw):
    entries = []
    pos = 0
    while pos + 110 <= len(raw):
        hdr = raw[pos:pos+110]
        if hdr[:6] != NEWC: break
        vals = [int(hdr[6+i*8:14+i*8], 16) for i in range(13)]
        namesize, filesize = vals[11], vals[6]
        namefield = raw[pos+110:pos+110+namesize]
        name = namefield.split(b"\0",1)[0].decode(errors="replace")
        dstart = (pos + 110 + namesize + 3) & ~3
        body = raw[dstart:dstart+filesize]
        entries.append({"vals":vals,"name":name,"data":body})
        pos = (dstart + filesize + 3) & ~3
        if name == "TRAILER!!!":
            break
    return entries, pos

def build_newc(entries):
    out = io.BytesIO()
    for e in entries:
        vals = list(e["vals"])
        name = e["name"].encode()
        namesize = len(name) + 1
        vals[11] = namesize
        vals[6] = len(e["data"])
        vals[9] = vals[10] = 0  # devmaj/devmin cosmetic
        hdr = NEWC + b"".join(("%08x" % (v & 0xffffffff)).encode() for v in vals)
        out.write(hdr)
        out.write(name + b"\0")
        while (out.tell() % 4) != 0: out.write(b"\0")
        out.write(e["data"])
        while (out.tell() % 4) != 0: out.write(b"\0")
    return out.getvalue()

def make_init(probe_present):
    return b"""#!/bin/sh
# xhci witness probe init - runs the register-contract validation then
# keeps the machine alive for inspection. USBWIT_* markers on console.
mount -t proc proc /proc 2>/dev/null
mount -t sysfs sys /sys 2>/dev/null
mount -t devtmpfs dev /dev 2>/dev/null
echo USBWIT_INIT_ALIVE
if [ -x /xhci_probe ]; then
  /xhci_probe
  echo USBWIT_PROBE_RC=$?
else
  echo USBWIT_NO_PROBE_BINARY
fi
echo USBWIT_INIT_DONE
exec /bin/sh
"""

def main():
    payload = open(sys.argv[1], "rb").read()
    probe = open(sys.argv[2], "rb").read()
    hits = scan_cpio(payload)
    if not hits:
        print("FAIL: no cpio magic found"); return 2
    # choose the hit whose parse reaches a TRAILER
    chosen = None
    for h in hits:
        try:
            entries, end = parse_newc(payload[h:])
            if entries and entries[-1]["name"] == "TRAILER!!!":
                chosen = (h, entries, end)
                break
        except Exception:
            continue
    if not chosen:
        print("FAIL: no parseable cpio with trailer"); return 2
    h, entries, end = chosen
    print("cpio at", hex(h), "entries", len(entries))
    names = [e["name"] for e in entries]
    # drop trailer, append probe + init, re-add trailer
    trailer = entries[-1]
    body_entries = entries[:-1]
    if "xhci_probe" not in names:
        pe = dict(trailer)
        pe["vals"] = list(trailer["vals"])
        pe["vals"][1] = 0o100755 << 16 | 0o755  # mode encoding regular+755 approx; refined below
        pe["name"] = "xhci_probe"
        pe["data"] = probe
        # proper newc mode field: vals[1] is ino in newc! correct indices:
        # 0 ino 1 mode 2 uid 3 gid 4 nlink 5 mtime 6 filesize ...
        pe["vals"][0] = 0x1234
        pe["vals"][1] = 0o100755
        pe["vals"][4] = 1
        body_entries.append(pe)
    # replace or add init
    have_init = "init" in [e["name"] for e in body_entries]
    ie = dict(trailer); ie["vals"] = list(trailer["vals"])
    ie["vals"][0] = 0x1235
    ie["vals"][1] = 0o100755
    ie["vals"][4] = 1
    ie["name"] = "init"
    ie["data"] = make_init(True)
    if have_init:
        body_entries = [e for e in body_entries if e["name"] != "init"]
    # init must sort first-ish; newc order only needs trailing TRAILER
    body_entries.insert(0, ie)
    body_entries.append(trailer)
    newcpio = build_newc(body_entries)
    print("new cpio size", len(newcpio), "old region", end)
    # repack: keep everything before cpio start, replace cpio region
    # pad/truncate: the payload expects the image at fixed offset; after the
    # cpio the kernel image may have trailing data we must preserve.
    rest = payload[h+end:]
    out = payload[:h] + newcpio
    # align4 trailer padding then append the rest verbatim
    while len(out) % 4: out += b"\0"
    out += rest
    open(sys.argv[3], "wb").write(out)
    print("wrote", sys.argv[3], len(out))
    return 0

if __name__ == "__main__":
    sys.exit(main())
