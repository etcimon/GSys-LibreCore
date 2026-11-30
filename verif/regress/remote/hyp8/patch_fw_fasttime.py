#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Create an accelerated-timer simulation variant of a hyp8 firmware ELF.

The canonical hyp8 boot DTB advertises a 12.5 MHz timebase, matching one RTC
tick per four core clocks at a nominal 50 MHz core clock.  That is the correct
platform convention, but early Linux CRNG initialization waits hundreds of
timer jiffies; in Verilator this costs hundreds of millions of core cycles.
For functional boot validation we therefore patch only the embedded
/cpus/timebase-frequency cell to 32768 Hz, the timebase used by the older
CVA6 simulation device trees.  The CPU RTL, OpenSBI image, kernel, rootfs and
all other DTB bytes are unchanged.
"""
import hashlib
import struct
import sys
from pathlib import Path

FDT_MAGIC = 0xD00DFEED
FDT_BEGIN_NODE = 1
FDT_END_NODE = 2
FDT_PROP = 3
FDT_NOP = 4
FDT_END = 9
CANONICAL_TIMEBASE = 12_500_000
FAST_TIMEBASE = 32_768


def align4(value):
    return (value + 3) & ~3


def cstring(blob, offset):
    end = blob.index(b"\0", offset)
    return blob[offset:end].decode("ascii"), align4(end + 1)


def patch_embedded_dtb(image, old_freq=CANONICAL_TIMEBASE, new_freq=FAST_TIMEBASE):
    needle = struct.pack(">I", FDT_MAGIC)
    starts = []
    pos = 0
    while True:
        pos = image.find(needle, pos)
        if pos < 0:
            break
        starts.append(pos)
        pos += 1
    if len(starts) != 1:
        raise ValueError(f"expected exactly one embedded FDT, found {len(starts)}")
    base = starts[0]
    header = struct.unpack_from(">10I", image, base)
    if header[0] != FDT_MAGIC:
        raise ValueError("bad FDT magic")
    totalsize, off_struct, off_strings = header[1], header[2], header[3]
    if totalsize <= 40 or base + totalsize > len(image):
        raise ValueError("embedded FDT size is out of range")
    struct_base = base + off_struct
    struct_end = struct_base + header[9]
    strings_base = base + off_strings

    out = bytearray(image)
    stack = []
    cursor = struct_base
    patched = []
    while cursor + 4 <= struct_end:
        token_offset = cursor
        (token,) = struct.unpack_from(">I", image, cursor)
        cursor += 4
        if token == FDT_BEGIN_NODE:
            name, cursor = cstring(image, cursor)
            if not stack:
                path = "/"
            else:
                path = "/".join(["", *[x for x in stack if x], name])
            stack.append(name)
        elif token == FDT_END_NODE:
            if stack:
                stack.pop()
        elif token == FDT_PROP:
            prop_len, name_off = struct.unpack_from(">II", image, cursor)
            cursor += 8
            data_off = cursor
            cursor += align4(prop_len)
            name_end = image.index(b"\0", strings_base + name_off)
            prop_name = image[strings_base + name_off:name_end].decode("ascii")
            node_path = "/" + "/".join(x for x in stack if x)
            if node_path == "/cpus" and prop_name == "timebase-frequency":
                if prop_len != 4:
                    raise ValueError("timebase-frequency is not one cell")
                (value,) = struct.unpack_from(">I", image, data_off)
                if value != old_freq:
                    raise ValueError(f"unexpected timebase-frequency {value}")
                struct.pack_into(">I", out, data_off, new_freq)
                patched.append((data_off, value, new_freq))
        elif token == FDT_NOP:
            pass
        elif token == FDT_END:
            break
        else:
            raise ValueError(f"bad FDT token {token} at {token_offset:#x}")
    if len(patched) != 1:
        raise ValueError(f"expected one /cpus timebase-frequency cell, found {len(patched)}")
    return bytes(out), patched[0]


def main(argv):
    if len(argv) != 3:
        print(f"usage: {argv[0]} INPUT_FW_ELF OUTPUT_FW_ELF", file=sys.stderr)
        return 2
    src = Path(argv[1])
    dst = Path(argv[2])
    image = src.read_bytes()
    patched, (offset, old, new) = patch_embedded_dtb(image)
    dst.parent.mkdir(parents=True, exist_ok=True)
    dst.write_bytes(patched)
    print(f"patched_offset={offset:#x} old={old} new={new}")
    print(f"input_sha256={hashlib.sha256(image).hexdigest()}")
    print(f"output_sha256={hashlib.sha256(patched).hexdigest()}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
