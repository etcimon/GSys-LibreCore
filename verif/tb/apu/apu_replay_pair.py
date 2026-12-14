#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Run one pinned VGSYS ABBA or BAAB experiment in a private remote proxy directory."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

from apu_perf import identity_diffs, parse_log
from apu_sim_training import training_passed


def fingerprint(paths):
    return {str(path): hashlib.sha256(path.read_bytes()).hexdigest() for path in paths}


def checked(log, session, warm):
    text = log.read_text()
    if (not training_passed(text, r"^PASS tb_g6lc_apu_vgsys\b")
            or f"session tape: {session}" not in text.splitlines()
            or ("DEV warm_directory:" in text) != warm):
        raise ValueError(f"invalid replay, see {log}")
    work = parse_log(log)
    if not all(work["pass"].get(k, 0) > 0 for k in ("cases", "checks", "cycles")):
        raise ValueError(f"incomplete replay: {log}")
    events = [re.sub(r" cycle=\d+", "", line) for line in text.splitlines()
              if line.startswith(("PHASE publication ", "PHASE pages "))]
    if events:
        work["event_sha256"] = hashlib.sha256("\n".join(events).encode()).hexdigest()
    return work


def compare(rows, warm):
    order = "".join(r["arm"] for r in rows)
    if order not in ("ABBA", "BAAB") or len(rows) != 4:
        raise ValueError("incomplete ABBA or BAAB pair")
    first = rows[0]["work"]
    cycles = {}
    for row in rows:
        current = row["work"]
        errors = identity_diffs("VGSYS", first, current)
        if errors:
            raise ValueError("; ".join(errors))
        if current.get("event_sha256") != first.get("event_sha256"):
            raise ValueError("page request or queue publication sequence changed")
        arm = row["arm"]
        n = current["pass"]["cycles"]
        if n != cycles.setdefault(arm, n) or (not warm and n != first["pass"]["cycles"]):
            raise ValueError("unexpected simulated cycle change")
    def ratio(key):
        return (sum(r[key] for r in rows if r["arm"] == "A")
                / sum(r[key] for r in rows if r["arm"] == "B"))
    # A four-run comparison can nominate a candidate, not promote a default.
    pairs = ((0, 1), (3, 2)) if order == "ABBA" else ((1, 0), (2, 3))
    consistently_faster = all(rows[i][key] > rows[j][key] for i, j in pairs
                              for key in ("wall_ns", "instructions", "host_cycles"))
    decision = ("startup comparison only" if warm else
                "candidate for replication" if consistently_faster else "no consistent gain")
    rates = {}
    for arm in ("A", "B"):
        samples = [r for r in rows if r["arm"] == arm]
        total = cycles[arm] * len(samples)
        rates[arm] = dict(sim_cycles_per_second=total * 1e9 / sum(r["wall_ns"] for r in samples),
                          instructions_per_sim_cycle=sum(r["instructions"] for r in samples) / total)
    return dict(simulated_cycles=cycles, wall_ratio=ratio("wall_ns"), decision=decision,
                rates=rates,
                host_cycle_ratio=ratio("host_cycles"),
                instruction_ratio=ratio("instructions"),
                host_throughput_ratio=ratio("wall_ns") * cycles["B"] / cycles["A"])


def profile(args, binaries, out, rows):
    """Collect a separate diagnostic run per arm. Never time perf record as ABBA."""
    tools = Path(__file__).resolve().parents[2] / "regress/remote"
    indexes = {}
    for arm, image in binaries.items():
        dest = out / arm
        dest.mkdir()
        log, data = dest / "replay.log", dest / "perf.data"
        warm = arm == "B" and args.warm_directory
        cmd = ["perf", "record", "-e", "instructions:u", "-c", "1000003", "--buildid-all",
               "-o", data, "--", image, "+vec=" + args.session]
        if warm:
            cmd.append("+warm_directory")
        with log.open("x") as stream:
            subprocess.run(cmd, cwd=args.tb, stdout=stream, stderr=subprocess.STDOUT,
                           timeout=300, check=True)
        if checked(log, args.session, warm) != next(r["work"] for r in rows if r["arm"] == arm):
            raise ValueError(f"profile changed checked work in {arm}")
        ingest = [sys.executable, tools / "analyze_objdump_hotpaths.py", "--elf", image]
        if image not in indexes:
            indexes[image] = dest / "native.db"
            with (dest / "native.json").open("x") as stream:
                subprocess.run([*ingest, "--db", indexes[image]], stdout=stream, check=True)
        capture = dest / "capture.db"
        with (dest / "capture.json").open("x") as stream:
            subprocess.run([*ingest, "--db", capture, "--native-db", indexes[image],
                            "--perf", data, "--time-bins", "100"], stdout=stream, check=True)
        query = [sys.executable, tools / "g6lc_sentinel_execution.py", "--native-db", indexes[image],
                 "--capture", capture, "--event", "instructions:u", "--limit", "50",
                 "--plugin", tools / "apu_vgsys_perf.lua", "--prefix", "Vtb_g6lc_apu_vgsys"]
        if warm:
            query.extend(["--holdout", out / "A/capture.db"])
        with (dest / "ranked.json").open("x") as stream:
            subprocess.run(query, stdout=stream, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", type=Path, required=True)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--candidate", type=Path)
    mode.add_argument("--warm-directory", action="store_true")
    parser.add_argument("--tb", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--session", required=True)
    parser.add_argument("--cpu", type=int, required=True)
    parser.add_argument("--order", choices=("ABBA", "BAAB"), default="ABBA",
                        help="reverse execution without exchanging baseline and candidate identities")
    parser.add_argument("--profile", action="store_true",
                        help="also record fresh perf/SQLite walkbacks; requires remote tooling and Lua")
    args = parser.parse_args()
    if not re.fullmatch(r"ue_[a-zA-Z0-9_]+", args.session):
        parser.error("expected a tape session")
    if args.warm_directory and not args.session.startswith(("ue_gpos_", "ue_cpos_")):
        parser.error("warm_directory requires a positive graphics or compute tape")
    out = args.out.resolve()
    out.mkdir()
    binaries = {"A": args.baseline.resolve(), "B": (args.candidate or args.baseline).resolve()}
    inputs = [*binaries.values(), *(args.tb / "vn_vectors" / (args.session + ext)
                                   for ext in (".hex", ".exp"))]
    hashes = fingerprint(inputs)
    if args.profile:
        for image in set(binaries.values()):
            if b"Build ID:" not in subprocess.check_output(["readelf", "-n", image]):
                parser.error(f"{image} lacks an ELF build ID; link with -Wl,--build-id")
    if not args.warm_directory and hashes[str(binaries["A"])] == hashes[str(binaries["B"])]:
        parser.error("identical executable images: no optimization to measure")
    os.sched_setaffinity(0, {args.cpu})
    rows = []
    report = dict(session=args.session, cpu=args.cpu, order=args.order, warm_directory=args.warm_directory,
                  binary_bytes={k: v.stat().st_size for k, v in binaries.items()},
                  sha256=hashes, binaries={k: str(v) for k, v in binaries.items()}, runs=rows)
    for i, arm in enumerate(args.order):
        log, counters = out / f"{i}{arm}.log", out / f"{i}{arm}.stat"
        warm = arm == "B" and args.warm_directory
        cmd = ["perf", "stat", "-x,", "-e", "instructions:u,cycles:u", "-o", counters,
               "--", binaries[arm], "+vec=" + args.session]
        if warm:
            cmd.append("+warm_directory")
        with log.open("x") as stream:
            start = time.monotonic_ns()
            subprocess.run(cmd, cwd=args.tb, stdout=stream, stderr=subprocess.STDOUT,
                           check=True, timeout=300, env=dict(os.environ, LC_ALL="C"))
            wall = time.monotonic_ns() - start
        work = checked(log, args.session, warm)
        counts = {}
        for line in counters.read_text().splitlines():
            fields = line.split(",")
            if len(fields) >= 5 and fields[2] in ("instructions:u", "cycles:u"):
                if float(fields[4]) < 99 or int(fields[0]) <= 0:
                    raise ValueError(f"unusable hardware counters: {counters}")
                counts[fields[2]] = int(fields[0])
        rows.append(dict(arm=arm, work=work, wall_ns=wall, instructions=counts["instructions:u"],
                         host_cycles=counts["cycles:u"]))
        print(arm, work["pass"], wall, counts, flush=True)
    report["comparison"] = compare(rows, args.warm_directory)
    if args.profile:
        profile(args, binaries, out, rows)
    if fingerprint(inputs) != hashes:
        raise ValueError("binary or tape changed during comparison")
    (out / "result.json").write_text(json.dumps(report, indent=2) + "\n")
    print(report["comparison"])


if __name__ == "__main__":
    main()
