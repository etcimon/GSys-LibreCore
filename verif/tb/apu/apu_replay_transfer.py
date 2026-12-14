#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Check a fixed-work ABBA/BAAB prediction against retained VGSYS evidence."""
import argparse
import json
import math
from pathlib import Path

from apu_replay_pair import checked, compare, fingerprint


def validate(directory):
    path = directory / "result.json"
    record = json.loads(path.read_bytes())
    session = record["session"]
    tapes = [Path(p) for p in record["sha256"] if Path(p).name in
             (session + ".hex", session + ".exp")]
    binaries = [Path(record["binaries"][a]) for a in "AB"]
    if ({p.suffix for p in tapes} != {".hex", ".exp"} or len(tapes) != 2
            or fingerprint(binaries + tapes) != record["sha256"]
            or len(set(fingerprint(binaries).values())) != 2):
        raise ValueError("missing, changed or identical replay inputs")
    evidence = [path]
    for i, row in enumerate(record["runs"]):
        if row["arm"] not in ("A", "B"):
            raise ValueError("unexpected arm")
        stem = directory / f"{i}{row['arm']}"
        log, stat = stem.with_suffix(".log"), stem.with_suffix(".stat")
        evidence.extend((log, stat))
        if checked(log, session, False) != row["work"]:
            raise ValueError("replay log differs from recorded work")
        for event, key in (("instructions:u", "instructions"), ("cycles:u", "host_cycles")):
            rows = [s.split(",") for s in stat.read_text().splitlines()]
            found = [r for r in rows if len(r) >= 5 and r[2] == event]
            if (len(found) != 1 or not 99 <= float(found[0][4]) <= 100
                    or int(found[0][0]) != row[key]):
                raise ValueError(f"invalid or changed counter: {stat} {event}")
    return record, fingerprint(evidence)


def judge(first, second):
    for key in ("session", "cpu", "binaries", "sha256"):
        if first[key] != second[key]:
            raise ValueError(f"changed {key} between orders")
    ratios = {}
    totals = {a: dict(wall_ns=0, instructions=0, host_cycles=0) for a in "AB"}
    witness = first["runs"][0]["work"]
    supported = True
    for order, record in (("ABBA", first), ("BAAB", second)):
        runs = record["runs"]
        if (record["warm_directory"] is not False or record["order"] != order
                or [r["arm"] for r in runs] != list(order)):
            raise ValueError("expected cold ABBA then BAAB with fixed binary roles")
        for row in runs:
            if row["work"] != witness:
                raise ValueError("checked work changed across trials")
            bucket = totals[row["arm"]]
            for key in bucket:
                if type(row[key]) is not int or row[key] <= 0:
                    raise ValueError(f"invalid {key}")
                bucket[key] += row[key]
        comparison = compare(runs, False)
        supported &= comparison["decision"] == "candidate for replication"
        ratios[order] = {k: comparison[k] for k in ("wall_ratio", "instruction_ratio", "host_cycle_ratio")}
    cycles = witness["pass"]["cycles"] * 4
    rates = {a: dict(sim_cycles_per_second=cycles * 1e9 / t["wall_ns"],
                     instructions_per_sim_cycle=t["instructions"] / cycles,
                     host_cycles_per_sim_cycle=t["host_cycles"] / cycles)
             for a, t in totals.items()}
    return dict(session=first["session"], cpu=first["cpu"], work=witness,
                prediction_supported=supported, ratios=ratios, rates=rates,
                mean_seconds_saved=(totals["A"]["wall_ns"] - totals["B"]["wall_ns"]) / 4e9)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("abba", type=Path)
    parser.add_argument("baab", type=Path)
    parser.add_argument("--extra-build-seconds", type=float,
                        help="optional scenario, not a measured cost or promotion gate")
    args = parser.parse_args()
    baseline, left = validate(args.abba)
    reverse, right = validate(args.baab)
    result = judge(baseline, reverse)
    result.update(inputs=baseline["sha256"], binaries=baseline["binaries"], evidence={**left, **right})
    cost = args.extra_build_seconds
    if cost is not None:
        if not math.isfinite(cost) or cost < 0:
            parser.error("extra build seconds must be finite and nonnegative")
        saved = result["mean_seconds_saved"]
        result.update(extra_build_seconds=cost,
                      break_even_runs=math.ceil(cost / saved) if saved > 0 else None)
    print(json.dumps(result, indent=2))
