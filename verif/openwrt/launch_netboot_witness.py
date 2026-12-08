#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Launch the OpenWrt networking boot witness on a netboot-class model.

Thin committed launcher: hands the frozen netboot fw_payload.elf to
``run_hyp8_witness.py`` on the networking-enabled hyp8 integration model.
The witness is judgment-by-milestone (NETWIT_* console markers), so the
tohost write is disabled and the run is stopped by bootwatch once the
packet verdict appears (or by the cycle budget).

Environment:
    NETBOOT_TAG       asset tag built by build_netboot_asset.py (netbootw1)
    NETBOOT_FW_SHA256 firmware sha256 (default: read from the run record)
    NETBOOT_INT_TAG   integration model tag (default: the macfix2 netboot47)
    NETBOOT_MAX_CYCLES cycle budget (default 800000000)
"""
import os
import subprocess
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))

tag = os.environ.get("NETBOOT_TAG", "netbootw1")
sha = os.environ.get("NETBOOT_FW_SHA256", "")
int_tag = os.environ.get("NETBOOT_INT_TAG", "hyp8-net-netboot47-macfix2-pgo-build")
maxcyc = int(os.environ.get("NETBOOT_MAX_CYCLES", "800000000"))

if not sha:
    print("NETBOOT_FW_SHA256 required (or extend to read firmware.sha256)", file=sys.stderr)
    sys.exit(2)

plus = os.environ.get(
    "NETBOOT_PLUSARGS_OVERRIDE",
    f"+time_out={maxcyc} +rvfi_notrace +core_notrace +smt_progress "
    "+smt_cyc_progress=50000 +stall_census +hang_dump=2000 +smt_stats",
)
run_tag = f"hyp8-netwitness-{tag}"
cmd = [
    sys.executable, "verif/regress/remote/testharness_proxy.py", "--timeout", "0",
    "py", "--tag", run_tag, "--threads", "1",
    "--env", "HYP8_ALLOW_OVERLAP=1",
    "--env", f"HYP8_INT_TAG={int_tag}",
    "--env", f"HYP8_FW_SHA256={sha}",
    "--env", "HYP8_TOHOST=0",
    "--env", f"HYP8_MAX_CYCLES={maxcyc}",
    "--env", f"HYP8_PLUSARGS={plus}",
    "verif/regress/remote/run_hyp8_witness.py",
]
env = dict(os.environ)
env.pop("SSH_AUTH_SOCK", None)
env.pop("SSH_AGENT_PID", None)
print("launch", run_tag, "fw", sha[:16], "model", int_tag)
subprocess.run(cmd, cwd=os.path.join(ROOT, "..", ".."), env=env, check=False)
