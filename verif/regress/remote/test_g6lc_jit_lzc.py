#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Cold mirrored runs of the retained VGSYS model and its scratch JIT arms."""
import argparse
import csv
import json
from pathlib import Path
import re
import subprocess
import time

from g6lc_jit_lzc import BASE, digest


def validate(args, session):
    for mode in ("shadow", "stale"):
        run = subprocess.run(["taskset", "-c", str(args.cpu), args.arms / mode, "+vec=" + session],
                             cwd=args.tb, capture_output=True, timeout=150)
        (args.out / f"{session}-{mode}.stderr").write_bytes(run.stderr)
        if mode == "stale":
            # The fragment-copy vector may leave every FMA lane idle. In that
            # case the shadow mutant still evaluates and checks every fresh result.
            if ((session == "ue_gpos_fsubocopy_1" or ((args.fma or args.resident) and args.active))
                    and (args.arms / "fma.h").exists()
                    and run.returncode == 0 and run.stdout == expected
                    and f"ORC calls={calls} hits={calls - 32}\n".encode() in run.stderr):
                print(session, "constant FMA outputs: stale mutant insensitive", flush=True)
                continue
            if run.returncode != 86 or b"init+compile_ns=" not in run.stderr:
                raise ValueError("stale cache mutation was not detected")
        else:
            run.check_returncode()
            if args.fma or args.resident:
                stages = re.findall(rb"FP stage=(\d+) calls=(\d+) hits=(\d+)", run.stderr)
                if ([int(i) for i, _, _ in stages] != list(range(4))
                        or any(not 0 < int(h) < int(c) for _, c, h in stages)):
                    raise ValueError("incomplete FP shadow coverage")
                print(session, stages, flush=True)
            if args.resident:
                groups = re.findall(rb"GROUP (\d+) calls=(\d+) idle=(\d+) active=(\d+) mixed=(\d+)",
                                    run.stderr)
                expected_groups = 9 if args.max_groups else (4 if args.divider else 3)
                if len(groups) != expected_groups:
                    raise ValueError(f"missing scheduled group counters: got {len(groups)}")
                if args.max_groups:
                    widths = {3: 9, 4: 9, 5: 2, 6: 16, 7: 56, 8: 2}
                    for gid in (8, 7, 6, 5, 4, 3):
                        ident, visits, idle, active, mixed = map(int, groups.pop())
                        w = widths[gid]
                        # GROUP 5 (2 recstore SRAMs) may be 100% idle after its initial sync on some compute vectors.
                        min_active = 2 if gid == 5 else (visits - idle)
                        if (ident != gid or not 0 < idle < visits or mixed > visits - idle
                                or not min_active <= active <= w * (visits - idle)):
                            raise ValueError(f"invalid max-group {gid} coverage: {ident, visits, idle, active, mixed}")
                    print(session, "max-groups verified (dsq+sram+rast)", flush=True)
                elif args.divider:
                    ident, visits, idle, active, mixed = map(int, groups.pop())
                    if (ident != 3 or not 0 < idle < visits or mixed > visits - idle
                            or not visits - idle <= active <= 9 * (visits - idle)):
                        raise ValueError("invalid divider mask coverage")
                    print(session, "divider", visits, idle, active, mixed, flush=True)
                print(session, groups, flush=True)
            calls, hits = map(int, re.search(rb"ORC calls=(\d+) hits=(\d+)", run.stderr).groups())
            if args.resident:
                totals = [(calls, calls - hits)] + [(int(c), int(c) - int(h))
                                                   for _, c, h in stages[::2]]
                for idx, group in enumerate(groups):
                    ident, visits, idle, active, mixed = map(int, group)
                    if (ident != idx or not 0 < idle < visits or mixed > visits - idle
                            or (visits * (8 if idx else 32), active) != totals[idx]):
                        raise ValueError(f"producer mask disagrees with resident execution: {group}")
            if not 0 < hits < calls:
                raise ValueError("expected both cache hits and misses")
            print(session, calls, hits, flush=True)
            expected = run.stdout
    return expected


def measure(args):
    order = ["base", "memo", "jit", "jitmemo", "aotmemo", "aot"]
    control = args.restore or args.fma or args.resident
    if control:
        if ((control / "kernel.bc").read_bytes() != (args.arms / "kernel.bc").read_bytes()
                or b"G6lcSlot" not in (args.arms / "fma.h").read_bytes()):
            raise ValueError("expected identical FMA bitcode and resident candidate")
        if args.fma and (b"g6lc_cast" not in (args.arms / "fma.h").read_bytes()
                         or b"G6lcSlot" not in (control / "fma.h").read_bytes()
                         or b"g6lc_cast" in (control / "fma.h").read_bytes()):
            raise ValueError("expected FMA-only resident control")
        comparison = "jitfma" if args.fma else "jitrestore"
        if args.resident and args.max_groups:
            root, = control.glob("jitmemo-*root__DepSet*__14.cpp")
            if ("dsq_mask" not in root.read_text() or "g6lc_sram_dirty" in root.read_text()):
                raise ValueError("expected fp-groups-dsq control without max-groups")
            comparison = "jitwide"
        elif args.resident and args.divider:
            root, = control.glob("jitmemo-*root__DepSet*__14.cpp")
            if ("dsq_mask" in root.read_text() or "g6lc_mask_fma" not in root.read_text()):
                raise ValueError("expected grouped FP control without divider")
            comparison = "jitgroups"
        elif args.resident:
            if (b"g6lc_cast" not in (control / "fma.h").read_bytes()
                    or b"g6lc_round_valid" in (control / "fma.h").read_bytes()
                    or b"g6lc_round_valid" not in (args.arms / "fma.h").read_bytes()):
                raise ValueError("expected ungrouped and grouped FP controls")
            comparison = "jitresident"
        order = ["base", comparison, "jitmemo", "memo"]
    images = {name: args.arms / name for name in order}
    if control:
        images[comparison] = control / "jitmemo"
    images["base"] = args.model / "replay"
    hashes = {name: digest(path.read_bytes()) for name, path in images.items()}
    if hashes["base"] != BASE:
        raise ValueError("wrong baseline")
    args.out.mkdir()
    sessions = ("ue_cpos_vec4arith_1", "ue_gpos_fsubocopy_1")
    if args.active:
        if not (args.fma or args.resident):
            raise ValueError("--active requires the combined FP comparison")
        sessions = ("ue_cpos_compare_1", "ue_cpos_math450_1")
        if args.active != "both":
            sessions = tuple(s for s in sessions if args.active in s)
    for session in sessions:
        expected = validate(args, session)
        # The pinned math450 control passes G2f with nine one-ULP differences.
        # Match its exact histogram as well as the complete stdout, not a tolerance.
        histogram = (b"ulp1=9 ulp2=0 maxulp=1 " if session == "ue_cpos_math450_1"
                     else b"ulp1=0 ulp2=0 maxulp=0 ")
        for index, name in enumerate(order + order[::-1]):
            path = args.out / f"{session}-{index}-{name}"
            stats = path.with_suffix(".stat")
            start = time.monotonic_ns()
            run = subprocess.run(["perf", "stat", "-x,", "-o", stats, "-e", "instructions:u,cycles:u",
                                  "--", "taskset", "-c", str(args.cpu), images[name], "+vec=" + session],
                                 cwd=args.tb, capture_output=True, check=True, timeout=150)
            elapsed = time.monotonic_ns() - start
            path.with_suffix(".log").write_bytes(run.stdout)
            path.with_suffix(".stderr").write_bytes(run.stderr)
            work = re.findall(rb"^PASS tb_g6lc_apu_vgsys cases=(\d+) checks=(\d+) cycles=(\d+)",
                              run.stdout, re.M)
            if (run.stdout != expected or len(work) != 1 or min(map(int, work[0])) <= 0
                    or histogram not in run.stdout):
                raise ValueError(f"work mismatch: {path}")
            counters = {row[2]: int(row[0]) for row in csv.reader(stats.read_text().splitlines())
                        if len(row) > 2 and row[2] in ("cycles:u", "instructions:u")}
            init = re.findall(rb"init\+compile_ns=(\d+)", run.stderr)
            if len(init) != int(name.startswith("jit")):
                raise ValueError(f"unexpected ORC status: {path}")
            row = dict(session=session, index=index, arm=name, image=hashes[name],
                       stdout=digest(run.stdout), cycles=int(work[0][2]), elapsed_ns=elapsed,
                       init_ns=int(init[0]) if init else 0, instructions=counters["instructions:u"],
                       host_cycles=counters["cycles:u"])
            path.with_suffix(".json").write_text(json.dumps(row) + "\n")
            print(session, name, round(row["instructions"] / row["cycles"], 2),
                  round(elapsed / 1e9, 3), row["init_ns"], flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("model", "arms", "tb", "out"):
        parser.add_argument(key, type=lambda p: Path(p).resolve())
    parser.add_argument("--cpu", type=int, required=True)
    parser.add_argument("--divider", action="store_true",
                        help="compare additional divider groups against --resident fp-groups")
    parser.add_argument("--max-groups", action="store_true",
                        help="compare producer-epoch dsq, SRAM and raster FMA against --resident fp-groups-dsq")
    parser.add_argument("--active", nargs="?", const="both", choices=("both", "math450", "compare"),
                        help="exercise real conversion, comparison and min/max workloads")
    controls = parser.add_mutually_exclusive_group()
    controls.add_argument("--resident", type=lambda p: Path(p).resolve(),
                          help="compare grouped FP against per-lane resident dispatch")
    controls.add_argument("--restore", type=lambda p: Path(p).resolve(),
                          help="compare resident FMA against the previous compact restore build")
    controls.add_argument("--fma", type=lambda p: Path(p).resolve(),
                          help="compare combined FP regions against the resident FMA-only build")
    args = parser.parse_args()
    if (args.divider or args.max_groups) and not args.resident:
        parser.error("--divider/--max-groups require --resident")
    measure(args)
