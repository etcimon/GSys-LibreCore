#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
# Add or replace a regular file in an align8 newc initramfs archive,
# preserving the align8 body-placement contract. Companion to
# verif/openwrt/inject_initramfs_init.py (same format logic).
# Usage: inject_file_align8.py --cpio in.cpio --file xhci_probe --as xhci_probe \
#          --mode 755 --init init.sh --out out.cpio
import argparse, stat, sys
from pathlib import Path

NEWC_MAGIC = b"070701"
HEADER_LEN = 110

def align4(v): return (v + 3) & ~3

def parse_newc(raw):
    entries = []
    pos = 0
    while pos + HEADER_LEN <= len(raw):
        header = raw[pos:pos+HEADER_LEN]
        if header[:6] != NEWC_MAGIC: break
        vals = [int(header[6+i*8:14+i*8], 16) for i in range(13)]
        namesize, filesize = vals[11], vals[6]
        namefield = raw[pos+HEADER_LEN:pos+HEADER_LEN+namesize]
        name = namefield.split(b"\0", 1)[0].decode(errors="replace")
        data_start = align4(pos + HEADER_LEN + namesize)
        data = raw[data_start:data_start+filesize]
        entries.append({"vals": vals, "name": name, "data": data,
                        "data_start_mod8": data_start % 8})
        pos = align4(data_start + filesize)
        if name == "TRAILER!!!":
            return entries, raw[pos:]
    raise SystemExit("newc archive has no TRAILER!!! entry")

def build_newc(entries):
    out = bytearray()
    for entry in entries:
        vals = list(entry["vals"])
        name = entry["name"].encode()
        data = entry["data"]
        vals[6] = len(data)
        base_namesize = len(name) + 1
        body_start = align4(len(out) + HEADER_LEN + base_namesize)
        namesize = base_namesize
        if stat.S_ISREG(vals[1]) and len(data) > 0 and body_start % 8 != 0:
            for extra in range(1, 9):
                cand = align4(len(out) + HEADER_LEN + base_namesize + extra)
                if cand % 8 == 0:
                    namesize = base_namesize + extra
                    body_start = cand
                    break
            else:
                raise SystemExit(f"cannot align body of {entry['name']}")
        vals[11] = namesize
        header = NEWC_MAGIC + b"".join(f"{v & 0xFFFFFFFF:08X}".encode() for v in vals)
        out += header
        out += name + b"\0" * (namesize - len(name))
        while len(out) % 4: out.append(0)
        if len(out) != body_start:
            raise SystemExit(f"body start mismatch for {entry['name']}")
        out += data
        while len(out) % 4: out.append(0)
    while len(out) % 512: out.append(0)
    return bytes(out)

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cpio", type=Path, required=True)
    ap.add_argument("--file", type=Path, action="append", default=[])
    ap.add_argument("--as-name", action="append", default=[])
    ap.add_argument("--mode", type=lambda x: int(x, 8), default=0o755)
    ap.add_argument("--init", type=Path)
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()

    entries, _ = parse_newc(args.cpio.read_bytes())
    mtime = entries[0]["vals"][5] if entries else 0

    if args.init is not None:
        script = args.init.read_bytes().replace(b"\r\n", b"\n")
        replaced = 0
        for entry in entries:
            if entry["name"] == "init":
                entry["data"] = script
                entry["vals"][1] = (entry["vals"][1] & ~0o777) | 0o755
                replaced += 1
        if replaced != 1:
            raise SystemExit(f"expected one init entry, found {replaced}")

    ino = max((e["vals"][0] for e in entries), default=0) + 1
    trailer_idx = next((i for i, e in enumerate(entries) if e["name"] == "TRAILER!!!"), len(entries))
    for fpath, asname in zip(args.file, args.as_name):
        body = fpath.read_bytes()
        vals = [ino, stat.S_IFREG | args.mode, 0, 0, 1, mtime, len(body), 3, 1, 1, 0, 0, 0]
        vals[11] = 0  # namesize recomputed in build_newc
        ent = {"vals": vals, "name": asname, "data": body, "data_start_mod8": 0}
        # replace if exists else insert before trailer
        existing = next((i for i, e in enumerate(entries) if e["name"] == asname), None)
        if existing is not None:
            entries[existing] = ent
        else:
            entries.insert(trailer_idx, ent)
            trailer_idx += 1
        ino += 1

    out = build_newc(entries)
    check, _ = parse_newc(out)
    if len(check) != len(entries):
        raise SystemExit("entry count mismatch")
    for before, after in zip(entries, check):
        if before["name"] != after["name"] or before["data"] != after["data"]:
            raise SystemExit(f"logical mismatch at {before['name']}")
        if stat.S_ISREG(after["vals"][1]) and len(after["data"]) > 0 and after["data_start_mod8"] != 0:
            raise SystemExit(f"align8 violation at {after['name']}")
    args.out.write_bytes(out)
    print(f"INJECT_OK entries={len(check)} out={len(out)}")

if __name__ == "__main__":
    main()
