#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Patch the embedded OpenWrt initramfs in a Linux payload image.

The hyp8 netprobe payload embeds a gzip-compressed newc initramfs in the
kernel image. This tool locates that stream, replaces only the ``init``
entry with a compact evidence collector, recompresses the archive with the
same deterministic gzip settings, and writes the stream back inside its
original byte capacity. No device nodes are extracted or recreated.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
import zlib
from pathlib import Path

PROBE_INIT = b"""#!/bin/sh
BB=/bin/busybox
echo NETPROBE_INIT
$BB mount -t proc proc /proc
$BB mount -t sysfs sysfs /sys
echo NETPROBE_DMESG_BEGIN
$BB dmesg|$BB grep -i -E 'virtio|eth0|random.mac'
echo NETPROBE_DMESG_END
$BB ls /sys/bus/virtio/devices /sys/bus/virtio/drivers /sys/class/net 2>&1
for i in /sys/class/net/*;do echo NETPROBE_NETDEV $i $($BB cat $i/address 2>/dev/null) $($BB cat $i/operstate 2>/dev/null);done
for i in /sys/bus/virtio/devices/*;do echo NETPROBE_VIRTIO $i device=$($BB cat $i/device 2>/dev/null) status=$($BB cat $i/status 2>/dev/null);done
echo NETPROBE_DONE
$BB poweroff -f
while :;do $BB sleep 60;done
"""


def align4(value: int) -> int:
    return (value + 3) & ~3


def find_initramfs(payload: bytes):
    for match in re.finditer(b"\x1f\x8b\x08", payload):
        pos = match.start()
        decoder = zlib.decompressobj(31)
        try:
            raw = decoder.decompress(payload[pos:])
        except zlib.error:
            continue
        if decoder.eof and raw.startswith(b"070701"):
            consumed = len(payload[pos:]) - len(decoder.unused_data)
            return pos, consumed, raw
    raise SystemExit("no gzip-compressed newc initramfs found in payload")


def parse_newc(raw: bytes):
    entries = []
    pos = 0
    while pos < len(raw):
        header_pos = pos
        if raw[pos : pos + 6] != b"070701":
            raise SystemExit(f"bad newc magic at offset {pos:#x}")
        fields = [int(raw[pos + 6 + i * 8 : pos + 14 + i * 8], 16) for i in range(13)]
        pos += 110
        namesize, filesize = fields[11], fields[6]
        name = raw[pos : pos + namesize - 1].decode()
        pos = align4(header_pos + 110 + namesize)
        data = raw[pos : pos + filesize]
        pos = align4(pos + filesize)
        entries.append([fields, name, data])
        if name == "TRAILER!!!":
            return entries, raw[pos:]
    raise SystemExit("newc archive has no TRAILER!!! entry")


def minimal_entries(entries, replacement: bytes):
    """Return the small rootfs needed by the probe shell.

    BusyBox is dynamically linked in the OpenWrt payload, so the musl libc,
    libgcc, dynamic-loader symlink, shell symlink, and console device nodes are
    retained. Everything else (network daemons, kernel modules, packaging
    metadata, and OpenWrt init machinery) is omitted to reduce simulated
    decompression and rootfs-population time.
    """
    wanted = [
        "bin",
        "bin/busybox",
        "bin/sh",
        "bin/ping",
        "sbin",
        "sbin/ifconfig",
        "sbin/ip",
        "lib",
        "lib/libc.so",
        "lib/libgcc_s.so.1",
        "lib/ld-musl-riscv64.so.1",
        "dev",
        "dev/console",
        "dev/null",
        "proc",
        "sys",
        "init",
        "TRAILER!!!",
    ]
    by_name = {name: (fields, data) for fields, name, data in entries}
    missing = [name for name in wanted if name not in by_name]
    if missing:
        raise SystemExit("missing entries required for minimal initramfs: " + ",".join(missing))
    reduced = []
    for name in wanted:
        fields, data = by_name[name]
        if name == "init":
            data = replacement
        reduced.append([list(fields), name, data])
    return reduced


def build_newc(entries, trailing: bytes) -> bytes:
    out = bytearray()
    for fields, name, data in entries:
        fields[6] = len(data)
        fields[11] = len(name) + 1
        out += b"070701" + b"".join((b"%08X" % field) for field in fields)
        out += name.encode() + b"\0"
        out += b"\0" * (align4(len(out)) - len(out))
        out += data
        out += b"\0" * (align4(len(out)) - len(out))
    out += trailing
    return bytes(out)


def gzip_deterministic(raw: bytes) -> bytes:
    proc = subprocess.run(
        ["gzip", "-n", "-9", "-c"], input=raw, stdout=subprocess.PIPE, check=True
    )
    return proc.stdout


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("input", type=Path, help="input Linux payload binary")
    parser.add_argument("output", type=Path, help="patched Linux payload binary")
    parser.add_argument(
        "--init-script",
        type=Path,
        help="replacement init script (default: compact virtio-net probe)",
    )
    parser.add_argument(
        "--minimal",
        action="store_true",
        help="reduce the initramfs to the probe shell, BusyBox, runtime libraries, and console nodes",
    )
    args = parser.parse_args()

    payload = bytearray(args.input.read_bytes())
    offset, capacity, raw = find_initramfs(bytes(payload))
    entries, trailing = parse_newc(raw)
    replacement = args.init_script.read_bytes() if args.init_script else PROBE_INIT
    if replacement.startswith(b"#!/bin/sh\r\n"):
        replacement = replacement.replace(b"\r\n", b"\n")

    if args.minimal:
        entries = minimal_entries(entries, replacement)
    else:
        matched = 0
        for entry in entries:
            if entry[1] == "init":
                entry[2] = replacement
                matched += 1
        if matched != 1:
            raise SystemExit(f"expected exactly one init entry, found {matched}")

    patched_raw = build_newc(entries, trailing)
    compressed = gzip_deterministic(patched_raw)
    if len(compressed) > capacity:
        raise SystemExit(
            f"compressed initramfs does not fit: {len(compressed)} > {capacity} bytes"
        )
    payload[offset : offset + capacity] = compressed + b"\0" * (capacity - len(compressed))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(payload)
    print(
        "patched initramfs "
        f"offset={offset:#x} capacity={capacity} compressed={len(compressed)} "
        f"padding={capacity - len(compressed)} entries={len(entries)}"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
