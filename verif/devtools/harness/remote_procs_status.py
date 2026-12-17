#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Inspect active Verilator/compiler/simulation processes and load average on the remote harness."""
import subprocess

KEYS = ("verilator", "gcc", "g++", "make", "run_hyp8", "__th_py", "Variane", "st_stream", "mc_l2", "python3")


def main():
    ps = subprocess.run(["ps", "-eo", "pid,etime,pcpu,args"], capture_output=True, text=True).stdout
    print("=== matching remote procs (pid etime pcpu cmd) ===")
    for line in ps.splitlines():
        if any(k in line for k in KEYS) and "ps -eo" not in line and "remote_procs_status" not in line:
            print(line[:200])
    print("=== loadavg ===")
    try:
        with open("/proc/loadavg") as fh:
            print(fh.read().strip())
    except OSError as exc:
        print("loadavg err", exc)


if __name__ == "__main__":
    main()
