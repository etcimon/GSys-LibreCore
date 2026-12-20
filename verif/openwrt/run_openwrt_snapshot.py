#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Parameterized orchestrator for Hyp8 `--savable` OpenWrt save/resume runs.

Wraps the validated remote pieces without hardcoding tags or closure paths:
  1. `build-model` — materialize a hyp8 source closure (`build_closure.py`) and
     build a `--savable` simulator executable via `run_hyp8_integration.py`
     (`HYP8_BUILD_SNAPSHOT=1`, pure `axi2mem` RAM by default so `snapshot.bin`
     avoids 256 MiB dual-flash-bank bloat).
  2. `build-asset` — build a console-primed OpenWrt `fw_payload.elf` via
     `verif/openwrt/build_netboot_asset.py` using `snapready_init.sh` (opens
     `/dev/ttyS0` before `G6LC_OPENWRT_READY\\n` to avoid `mock_uart` `FCR`
     first-byte loss).
  3. `save`        — launch a detached `hyp8_snapshot.py save` checkpoint job
     armed on `G6LC_OPENWRT_READY\\n` (or an explicit `--marker` / `--cycle`).
  4. `resume`      — launch a detached `hyp8_snapshot.py resume` run injecting
     either a shell `--line` or `--bun-script` (defaults to OpenWrt release +
     uptime verification when neither is given).
  5. `status`      — inspect `state.json`, `run.log`, and `uart.txt` (`RESVAL_*`
     / `G6LC_OPENWRT_READY` markers).
"""
from __future__ import annotations

import argparse
import os
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
REMOTE_DIR = ROOT / "verif/regress/remote"
BUILD_CLOSURE = REMOTE_DIR / "hyp8/build_closure.py"
RUN_INTEG = REMOTE_DIR / "run_hyp8_integration.py"
PROXY = REMOTE_DIR / "testharness_proxy.py"
SNAPSHOT = REMOTE_DIR / "hyp8_snapshot.py"
BUILD_ASSET = ROOT / "verif/openwrt/build_netboot_asset.py"
SNAPREADY_INIT = ROOT / "verif/openwrt/snapready_init.sh"
RESUMECHECK_TS = ROOT / "verif/net/resumecheck.ts"

DEFAULT_VLT_DIR = "/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip"
DEFAULT_RUNTIME_DIGEST = "1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4"
DEFAULT_GCC_DIR = "/opt/testharness/toolchains/gcc-16.2.0-znver4"
DEFAULT_DIAG_FLAGS = (
    "+smt_cyc_progress=500000",
    "+stall_census",
    "+hang_dump=8000",
)
DEFAULT_RESUME_LINE = "cat /etc/openwrt_release 2>/dev/null || true; uname -a; cat /proc/uptime"


def build_parser() -> argparse.ArgumentParser:
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="action", required=True)

    bm = sub.add_parser("build-model", help="build a --savable hyp8 or hyp8_mc model remotely")
    bm.add_argument("--tag", required=True, help="remote integration run tag")
    bm.add_argument("--closure", type=Path, help="local closure output path (default: .devin-tmp/closure-<tag>)")
    bm.add_argument("--mc", action="store_true", help="build g6lc64_hyp8_mc instead of scalar g6lc64_hyp8")
    bm.add_argument("--verilator-dir", default=os.environ.get("HYP8_VERILATOR_DIR", DEFAULT_VLT_DIR))
    bm.add_argument("--runtime-digest", default=os.environ.get("HYP8_RUNTIME_DIGEST", DEFAULT_RUNTIME_DIGEST))
    bm.add_argument("--toolchain", default=os.environ.get("HYP8_BUILD_TOOLCHAIN", DEFAULT_GCC_DIR))
    bm.add_argument("--jobs", type=int, default=10)
    bm.add_argument("--timeout", type=int, default=3600)

    ba = sub.add_parser("build-asset", help="build a console-primed OpenWrt snapshot firmware ELF")
    ba.add_argument("--tag", default="snapready01", help="asset tag -> /opt/testharness/runs/fw1cpu-<tag>/output/fw_payload.elf")
    ba.add_argument("--init", type=Path, default=SNAPREADY_INIT, help="initramfs /init script (default: snapready_init.sh)")
    ba.add_argument("--full-rootfs", action="store_true", help="keep full unpruned rootfs instead of --fast-witness")
    ba.add_argument("--no-patch-initcalls", action="store_true", help="use cmdline initcall_blacklist instead of table patching")

    sv = sub.add_parser("save", help="launch detached hyp8_snapshot.py save for OpenWrt")
    sv.add_argument("tag", help="snapshot tag under /opt/testharness/runs/hyp8-snapshots/<tag>")
    sv.add_argument("--model", required=True, help="absolute remote Variane_testharness path (or build tag)")
    sv.add_argument("--firmware", required=True, help="absolute remote OpenWrt fw_payload.elf path (or asset tag)")
    sv.add_argument("--marker", default="G6LC_OPENWRT_READY\n", help="UART marker triggering snapshot save")
    sv.add_argument("--cycle", type=int, help="optional diagnostic cycle boundary instead of --marker")
    sv.add_argument("--cap", type=int, default=400000000, help="absolute cycle cap")
    sv.add_argument("--tohost", type=lambda x: int(x, 0), default=0)
    sv.add_argument("--no-diag", action="store_true",
                    help="omit default +smt_cyc_progress/+stall_census/+hang_dump tracedb flags")
    sv.add_argument("--extra-flag", dest="extra_flags", action="append", default=[],
                    help="additional simulator +plusarg passed to hyp8_snapshot.py save")

    rs = sub.add_parser("resume", help="resume a saved OpenWrt snapshot and inject shell or Bun commands")
    rs.add_argument("tag", help="new resume run tag under /opt/testharness/runs/hyp8-snapshots/<tag>")
    rs.add_argument("--from", dest="source_snap", required=True, help="saved snapshot tag")
    rs.add_argument("--line", help="shell command line injected into console.in")
    rs.add_argument("--bun-script", type=Path, help="local TypeScript suite uploaded to console.in (e.g. verif/net/resumecheck.ts)")
    rs.add_argument("--bun-resumecheck", action="store_true", help="shortcut for --bun-script verif/net/resumecheck.ts")
    rs.add_argument("--script-dest", default="/tmp/g6lc_resume_script.ts")

    st = sub.add_parser("status", help="check status and recent UART/log output of a snapshot/resume tag")
    st.add_argument("tag", help="snapshot or resume tag")
    return ap


def resolve_remote_model(spec: str) -> str:
    if spec.startswith("/"):
        return spec
    return f"/opt/testharness/runs/{spec}/output/model/Variane_testharness"


def resolve_remote_firmware(spec: str) -> str:
    if spec.startswith("/"):
        return spec
    return f"/opt/testharness/runs/fw1cpu-{spec}/output/fw_payload.elf"


def build_command(args: argparse.Namespace, py: str = sys.executable) -> list[list[str]]:
    if args.action == "build-model":
        closure = (args.closure or (ROOT / ".devin-tmp" / f"closure-{args.tag}")).resolve()
        step1 = [py, str(BUILD_CLOSURE), *(["--mc"] if args.mc else []), str(closure)]
        env_Pairs = [
            f"HYP8_VERILATOR_DIR={args.verilator_dir}",
            f"HYP8_RUNTIME_DIR={args.verilator_dir}/runtime",
            f"HYP8_RUNTIME_DIGEST={args.runtime_digest}",
            f"HYP8_BUILD_TOOLCHAIN={args.toolchain}",
            "HYP8_BUILD_SNAPSHOT=1",
            "HYP8_BUILD_CLOCK_SKIP=off",
            "HYP8_BUILD_TUNING=off",
            "HYP8_BUILD_SENTINEL=0",
            "HYP8_BUILD_PGO=0",
            "HYP8_BUILD_ALLOW_NOPGO=1",
            f"HYP8_BUILD_JOBS={args.jobs}",
            f"HYP8_BUILD_TIMEOUT={args.timeout}",
        ]
        if args.mc:
            env_Pairs.extend(["HYP8_BUILD_TARGET=g6lc64_hyp8_mc", "HYP8_LINT_MC=1"])
        step2 = [py, str(PROXY), "--timeout", str(args.timeout), "py", str(RUN_INTEG),
                 "--tag", args.tag, "--data", str(closure)]
        for pair in env_Pairs:
            step2.extend(["--env", pair])
        return [step1, step2]

    if args.action == "build-asset":
        cmd = [py, str(BUILD_ASSET), "--tag", args.tag, "--init", str(args.init.resolve())]
        if not args.full_rootfs:
            cmd.append("--fast-witness")
        if not args.no_patch_initcalls:
            cmd.append("--patch-initcalls")
        return [cmd]

    if args.action == "save":
        cmd = [py, str(SNAPSHOT), "save", args.tag,
               "--model", resolve_remote_model(args.model),
               "--firmware", resolve_remote_firmware(args.firmware),
               "--cap", str(args.cap), "--tohost", hex(args.tohost)]
        diag_flags = [] if getattr(args, "no_diag", False) else list(DEFAULT_DIAG_FLAGS)
        for fl in [*diag_flags, *(getattr(args, "extra_flags", None) or [])]:
            cmd.extend(["--extra-flag", fl])
        if args.cycle is not None:
            cmd.extend(["--cycle", str(args.cycle)])
        else:
            cmd.extend(["--marker", args.marker])
        return [cmd]

    if args.action == "resume":
        cmd = [py, str(SNAPSHOT), "resume", args.tag, "--from", args.source_snap]
        bun_script = RESUMECHECK_TS if args.bun_resumecheck else args.bun_script
        if args.line is not None:
            cmd.extend(["--line", args.line])
        elif bun_script is None:
            cmd.extend(["--line", DEFAULT_RESUME_LINE])
        if bun_script is not None:
            cmd.extend(["--bun-script", str(bun_script.resolve()), "--script-dest", args.script_dest])
        return [cmd]

    if args.action == "status":
        return [[py, str(SNAPSHOT), "status", args.tag]]

    raise ValueError(f"unknown action: {args.action}")


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    env = dict(os.environ, MSYS_NO_PATHCONV="1")
    for cmd in build_command(args):
        rc = subprocess.run(cmd, cwd=ROOT, env=env).returncode
        if rc != 0:
            return rc
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
