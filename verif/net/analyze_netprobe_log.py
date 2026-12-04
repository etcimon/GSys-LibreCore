#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Analyze a hyp8 Linux virtio-net probe log.

The hyp8 testharness emits one ``[uart] X`` record per serial byte and periodic
``[cycprog] ... cyc=N ... retired=M ... last_pc=P`` progress records. This
script reconstructs the serial stream, reports first-hit evidence with the
nearest preceding simulation cycle, and optionally enforces a completion gate.
"""
from __future__ import annotations

import argparse
import bisect
import re
import sys
from pathlib import Path

CYCPROG = re.compile(
    rb"\[cycprog\].*?\bcyc=(\d+)\b.*?\bretired=(\d+)\b.*?\blast_pc=([0-9a-fA-Fx]+)"
)
UART = re.compile(rb"\[uart\] (.)", re.DOTALL)

CHECKS = [
    ("linux_banner", re.compile(r"Linux version", re.I)),
    ("netprobe_init", re.compile(r"NETPROBE_INIT")),
    ("netprobe_done", re.compile(r"NETPROBE_DONE")),
    ("static_console", re.compile(r"NETPROBE_STATIC_CONSOLE")),
    ("static_tty_ready", re.compile(r"NETPROBE_STATIC_TTY_READY")),
    ("static_tty_fail", re.compile(r"NETPROBE_STATIC_TTY_FAIL")),
    ("static_net_init", re.compile(r"NETPROBE_STATIC_NET_INIT")),
    ("static_console_fd", re.compile(r"NETPROBE_STATIC_CONSOLE_FD")),
    ("static_tty_fd", re.compile(r"NETPROBE_STATIC_TTY_FD")),
    ("control_socket", re.compile(r"NETPROBE_CONTROL_SOCKET")),
    ("mount_proc_rc", re.compile(r"NETPROBE_MOUNT_PROC_RC")),
    ("set_addr_rc", re.compile(r"NETPROBE_SET_ADDR_RC")),
    ("get_hwaddr_rc", re.compile(r"NETPROBE_GET_HWADDR_RC")),
    ("mac012", re.compile(r"NETPROBE_MAC012")),
    ("mac345", re.compile(r"NETPROBE_MAC345")),
    ("devmac_valid", re.compile(r"NETPROBE_DEVMAC_VALID")),
    ("set_hwaddr_rc", re.compile(r"NETPROBE_SET_HWADDR_RC")),
    ("set_flags_rc", re.compile(r"NETPROBE_SET_FLAGS_RC")),
    ("udp_socket", re.compile(r"NETPROBE_UDP_SOCKET")),
    ("sendto_rc", re.compile(r"NETPROBE_SENDTO_RC")),
    ("counters0_rc", re.compile(r"NETPROBE_COUNTERS0_RC")),
    ("counters1_rc", re.compile(r"NETPROBE_COUNTERS1_RC")),
    ("rx0", re.compile(r"NETPROBE_RX0")),
    ("rx1", re.compile(r"NETPROBE_RX1")),
    ("tx0", re.compile(r"NETPROBE_TX0")),
    ("tx1", re.compile(r"NETPROBE_TX1")),
    ("tohost_open_rc", re.compile(r"NETPROBE_TOHOST_OPEN_RC")),
    ("tohost_write_rc", re.compile(r"NETPROBE_TOHOST_WRITE_RC")),
    ("packet_pass", re.compile(r"NETPROBE_PACKET_PASS")),
    ("packet_fail", re.compile(r"NETPROBE_PACKET_FAIL")),
    ("packet_count", re.compile(r"NETPROBE_PACKET_COUNT")),
    ("virtio_mmio", re.compile(r"virtio_mmio", re.I)),
    ("virtio_net", re.compile(r"virtio_net", re.I)),
    ("random_mac", re.compile(r"random mac", re.I)),
    ("eth0", re.compile(r"\beth0\b", re.I)),
    ("login", re.compile(r"login:", re.I)),
    ("panic", re.compile(r"panic", re.I)),
    ("oops", re.compile(r"oops", re.I)),
    ("bug", re.compile(r"bug:", re.I)),
]


def parse(path: Path):
    data = path.read_bytes()
    uart_hits = [(m.start(), m.group(1)) for m in UART.finditer(data)]
    pieces = []
    char_events = []
    for event_index, (_, byte) in enumerate(uart_hits):
        decoded = byte.decode(errors="replace")
        pieces.append(decoded)
        char_events.extend([event_index] * len(decoded))
    text = "".join(pieces)
    cycles = []
    for m in CYCPROG.finditer(data):
        cycles.append((m.start(), int(m.group(1)), int(m.group(2)), m.group(3).decode()))
    return data, uart_hits, text, cycles, char_events


def cycle_at(pos: int, cycles) -> int | None:
    if not cycles:
        return None
    positions = [x[0] for x in cycles]
    idx = bisect.bisect_right(positions, pos) - 1
    return cycles[idx][1] if idx >= 0 else None


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("log", type=Path)
    ap.add_argument("--tail", type=int, default=800, help="serial tail characters to print")
    ap.add_argument(
        "--require",
        choices=("none", "linux", "probe", "packet"),
        default="none",
        help="gate: linux banner, virtio probe evidence, or packet/interface evidence",
    )
    args = ap.parse_args()

    data, uart_hits, text, cycles, char_events = parse(args.log)
    print(f"log={args.log} bytes={len(data)} uart_chars={len(text)} cycprog={len(cycles)}")
    if cycles:
        cyc, retired, pc = cycles[-1][1], cycles[-1][2], cycles[-1][3]
        print(f"progress_last cycles={cyc} retired={retired} last_pc={pc}")

    for name, regex in CHECKS:
        m = regex.search(text)
        if not m:
            print(f"{name}: absent")
            continue
        event_index = char_events[m.start()] if m.start() < len(char_events) else 0
        file_pos = uart_hits[event_index][0] if uart_hits else 0
        cyc = cycle_at(file_pos, cycles)
        snippet = text[max(0, m.start() - 45) : m.end() + 80].replace("\n", "\n")
        print(f"{name}: hit cycle={cyc if cyc is not None else '?'} :: {snippet}")

    if args.tail:
        print("--- serial tail ---")
        print(text[-args.tail :])
        print("--- end serial tail ---")

    if args.require == "none":
        return 0
    if args.require == "linux":
        return 0 if re.search(r"Linux version", text, re.I) else 1
    if args.require == "probe":
        probe = re.search(r"virtio_net", text, re.I) or re.search(r"random mac", text, re.I)
        return 0 if probe else 1
    # Packet closure is stricter than interface visibility: the initramfs
    # witness must have observed both TX and RX packet counters increasing.
    return 0 if re.search(r"NETPROBE_PACKET_PASS", text) else 1


if __name__ == "__main__":
    sys.exit(main())
