#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""evwatch_universal.py - reassembling uart evidence watcher for hyp8 sims.

The hyp8 testbench logs uart output byte-per-line as `[uart] X` tags in
run-hyp8.log, so contiguous kernel printk lines NEVER appear in the raw log:
grep-based evidence capture against the log is structurally blind. This
watcher reassembles the byte stream (regex `\[uart\] (.)` with DOTALL,
one byte per tag, newline bytes included) into uart-stream.txt and scans
the reassembled lines for driver-evidence patterns, deduplicated, into
linux-driver-evidence.txt. Writes ARCHIVER_DONE when the sim terminates.

Usage: setsid nohup python3 evwatch_universal.py <run-output-dir> &
"""
import re, time, sys
from pathlib import Path
def watch(outdir):
    OUT = Path(outdir)
    dest = OUT / "linux-driver-evidence.txt"
    uartdest = OUT / "uart-stream.txt"
    pat = re.compile(r"pci|xhci|usb|hub ", re.I)
    log = OUT / "run-hyp8.log"
    bytepat = re.compile(rb"\[uart\] (.)", re.S)
    off = 0
    carry = b""
    line = ""
    seen = set()
    deadline = time.time() + 30*3600
    done = False
    while time.time() < deadline and not done:
        try:
            size = log.stat().st_size
        except FileNotFoundError:
            time.sleep(60); continue
        if size < off: off = 0
        if size > off:
            with log.open("rb") as f:
                f.seek(off)
                data = f.read()
                off += len(data)
            data = carry + data
            # hold back a trailing partial tag
            tail = data[-12:]
            hold = 0
            idx = data.rfind(b"[uart]")
            if idx >= len(data) - 8:
                hold = len(data) - idx
            scan = data[:len(data)-hold] if hold else data
            carry = data[len(scan):]
            out_bytes = bytearray()
            for m in bytepat.finditer(scan):
                out_bytes += m.group(1)
            if out_bytes:
                with uartdest.open("ab") as u: u.write(bytes(out_bytes))
                for ch in bytes(out_bytes).decode(errors="replace"):
                    line += ch
                    if ch == "\n" or len(line) > 400:
                        s = line.strip()
                        if s and pat.search(s) and len(s) < 300 and s not in seen:
                            seen.add(s)
                            with dest.open("a") as o: o.write(s + chr(10))
                        line = ""
        try:
            with log.open("rb") as f:
                f.seek(max(0, size-4000))
                tailtxt = f.read().decode(errors="replace")
        except FileNotFoundError:
            tailtxt = ""
        if "*** SUCCESS ***" in tailtxt or "*** FAILED ***" in tailtxt or "*** TERMINATED" in tailtxt:
            done = True
        if not done:
            time.sleep(60)
    with dest.open("a") as o: o.write("ARCHIVER_DONE" + chr(10))

watch(sys.argv[1])
