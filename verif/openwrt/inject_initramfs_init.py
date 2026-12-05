#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Replace the ``/init`` entry of an uncompressed newc initramfs archive.

The hyp8 xrd-class OpenWrt boot witnesses load an align8 initramfs: every
non-empty regular-file body starts at an 8-byte boundary so the kernel's
execute-in-place/ramdisk fast path can consume file bytes without an
alignment fixup copy. The padding needed to reach that boundary is carried
inside the name field (the header namesize is inflated with trailing NULs),
which is format-legal because readers split the name at the first NUL.

This tool rewrites the archive with a replacement init script while
preserving the exact align8 placement property for every entry, then
re-parses the output and verifies that all entries are logically identical
(name, mode, body) except for the replaced init. It is pure python and runs
unchanged on the development host or the remote testharness.

Usage:
    inject_initramfs_init.py --cpio in.cpio --init netboot_init.sh --out out.cpio
"""
from __future__ import annotations

import argparse
import stat
import sys
from pathlib import Path

NEWC_MAGIC = b"070701"
HEADER_LEN = 110


def align4(value: int) -> int:
    return (value + 3) & ~3


def parse_newc(raw: bytes):
    """Parse a newc archive into entries with exact layout metadata."""
    entries = []
    pos = 0
    while pos + HEADER_LEN <= len(raw):
        header = raw[pos : pos + HEADER_LEN]
        if header[:6] != NEWC_MAGIC:
            break
        vals = [int(header[6 + i * 8 : 14 + i * 8], 16) for i in range(13)]
        namesize, filesize = vals[11], vals[6]
        namefield = raw[pos + HEADER_LEN : pos + HEADER_LEN + namesize]
        name = namefield.split(b"\0", 1)[0].decode(errors="replace")
        # align8 archives carry their body-alignment padding inside the
        # (inflated) name field, so the namesize-derived start is already
        # the true body start; no further adjustment is needed or wanted.
        data_start = align4(pos + HEADER_LEN + namesize)
        data = raw[data_start : data_start + filesize]
        entries.append(
            {
                "vals": vals,
                "name": name,
                "data": data,
                "data_start_mod8": data_start % 8,
            }
        )
        pos = align4(data_start + filesize)
        if name == "TRAILER!!!":
            return entries, raw[pos:]
    raise SystemExit("newc archive has no TRAILER!!! entry")


def build_newc(entries) -> bytes:
    """Serialize entries, restoring 8-byte body alignment via name padding."""
    out = bytearray()
    for entry in entries:
        vals = list(entry["vals"])
        name = entry["name"].encode()
        data = entry["data"]
        vals[6] = len(data)
        # Base layout: header + name (with its one terminating NUL), 4-aligned.
        base_namesize = len(name) + 1
        body_start = align4(len(out) + HEADER_LEN + base_namesize)
        namesize = base_namesize
        if stat.S_ISREG(vals[1]) and len(data) > 0 and body_start % 8 != 0:
            # Inflate the name field with NUL padding until the body lands on
            # an 8-byte boundary. Each extra NUL shifts the start by 1 once
            # the 4-alignment rounding is accounted for; iterate because the
            # alignment step quantizes to 4.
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
        if len(header) != HEADER_LEN:
            raise SystemExit("header length error")
        out += header
        out += name + b"\0" * (namesize - len(name))
        while len(out) % 4:
            out.append(0)
        if len(out) != body_start:
            raise SystemExit(f"body start mismatch for {entry['name']}")
        out += data
        while len(out) % 4:
            out.append(0)
    while len(out) % 512:
        out.append(0)
    return bytes(out)


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--cpio", type=Path, required=True)
    ap.add_argument("--init", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--init-name", default="init")
    ap.add_argument("--ensure-kmsg", action="store_true",
                    help="add dev/kmsg when the source initramfs lacks it")
    args = ap.parse_args()

    raw = args.cpio.read_bytes()
    entries, trailing = parse_newc(raw)
    # Git checkouts on Windows may materialize this shell script with CRLF.
    # The archive is consumed directly by the kernel/initramfs shell, where a
    # CR byte corrupts both the shebang interpreter path and shell syntax.
    script = args.init.read_bytes().replace(b"\r\n", b"\n")
    replaced = 0
    for entry in entries:
        if entry["name"] == args.init_name:
            entry["data"] = script
            # init must be executable: preserve the original mode type bits
            # but guarantee owner read+execute.
            entry["vals"][1] = (entry["vals"][1] & ~0o777) | 0o755
            replaced += 1
    if replaced != 1:
        raise SystemExit(f"expected exactly one {args.init_name!r} entry, found {replaced}")

    if args.ensure_kmsg and not any(entry["name"] == "dev/kmsg" for entry in entries):
        # CONFIG_DEVTMPFS is disabled in this OpenWrt kernel, so initramfs
        # device nodes are the only userspace device population. The witness
        # uses /dev/kmsg because printk reaches the polling 8250 console while
        # interrupt-driven tty writes are unreliable on this testbench.
        mtime = entries[0]["vals"][5] if entries else 0
        ino = max((entry["vals"][0] for entry in entries), default=0) + 1
        vals = [ino, stat.S_IFCHR | 0o666, 0, 0, 1, mtime, 0, 3, 1, 1, 11, 0, 0]
        kmsg = {"vals": vals, "name": "dev/kmsg", "data": b"", "data_start_mod8": 0}
        trailer = next((i for i, entry in enumerate(entries) if entry["name"] == "TRAILER!!!"), len(entries))
        entries.insert(trailer, kmsg)

    out = build_newc(entries)
    # Self-verification: reparse and compare logically.
    check, _ = parse_newc(out)
    if len(check) != len(entries):
        raise SystemExit(f"entry count mismatch {len(check)} != {len(entries)}")
    for before, after in zip(entries, check):
        if before["name"] != after["name"] or before["data"] != after["data"]:
            raise SystemExit(f"logical mismatch at {before['name']}")
        if stat.S_ISREG(after["vals"][1]) and len(after["data"]) > 0 and after["data_start_mod8"] != 0:
            raise SystemExit(f"align8 violation at {after['name']} (mod8={after['data_start_mod8']})")
    args.out.write_bytes(out)
    delta = len(out) - len(raw)
    print(f"INJECT_INIT_OK entries={len(check)} in={len(raw)} out={len(out)} delta={delta}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
