#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Join final AST accesses by declaration and receiver. Evidence, never skip authority."""
import argparse
from collections import Counter, defaultdict
from dataclasses import dataclass, field
import json
from pathlib import Path
import re


@dataclass
class Function:
    name: str
    slow: bool
    loose: bool
    reads: set = field(default_factory=set)
    writes: set = field(default_factory=set)
    feedback: set = field(default_factory=set)
    barriers: set = field(default_factory=set)


def analyze(lines):
    if next(lines, "").rstrip("\n") != "sentinel-owners-1":
        raise ValueError("wrong ownership schema")
    funcs, names = {}, {}
    calls = defaultdict(set)
    external = defaultdict(set)
    fn = None
    for line in lines:
        tag, *args = line.rstrip("\n").split("\t")
        if tag == "F":
            fid, name, slow, loose = args
            if fid in funcs:
                raise ValueError("duplicate function id")
            fn = funcs[fid] = Function(name, bool(int(slow)), bool(int(loose)))
        elif fn is None:
            raise ValueError("missing function")
        elif tag == "C":
            target, receiver = args
            calls[target].add(receiver)
            fn.barriers.add("call")
        elif tag == "B":
            fn.barriers.add(args[0])
        elif tag == "V":
            var, name, receiver, access, word, feedback, simple, mask = args
            if names.setdefault(var, name) != name or access not in ("R", "W", "X"):
                raise ValueError("inconsistent declaration or access")
            if receiver != "this":
                if access != "R":
                    external[var].add(fid)
                continue
            if access == "X" or simple != "1":
                fn.barriers.add("complex-storage")
            if access != "W":
                fn.reads.add(var)
            if access != "R":
                fn.writes.add(var)
            if feedback == "1":
                fn.feedback.add((var, int(word), int(mask) if mask else None))
        else:
            raise ValueError("unknown ownership record")

    # Resolve only explicit single-instance calls. A shared function can
    # invalidate several instances, but cannot serve as a unique producer.
    def instance(fid):
        targets = calls[fid]
        if len(targets) == 1 and funcs[fid].loose:
            target = next(iter(targets))
            if re.fullmatch(r"\(&vlSymsp->\w+\)", target):
                return target
        return None

    receivers = {i: instance(i) for i in funcs}
    writers = defaultdict(set)
    for i, f in funcs.items():
        for var in f.writes:
            writers[receivers[i], var].add(i)

    def phase(f):
        if "___nba_" in f.name and not f.slow:
            return "nba"
        if f.slow or "___eval_initial" in f.name:
            return "cold"
        return "other"

    regions = []
    for i, f in funcs.items():
        receiver = receivers[i]
        if not receiver or phase(f) != "nba" or not f.writes:
            continue
        incoming, shared, cold, unresolved = defaultdict(set), set(), set(), set()
        for var in f.reads | f.writes:
            for other in (writers[receiver, var] | writers[None, var] | external[var]) - {i}:
                if phase(funcs[other]) == "cold":
                    cold.add(other)
                elif receivers[other] != receiver or other in external[var] or phase(funcs[other]) != "nba":
                    unresolved.add(var)
                else:
                    if var in f.reads:
                        incoming[other].add(var)
                    if var in f.writes:
                        shared.add(var)
        barriers = set(f.barriers)
        if unresolved:
            barriers.add("unresolved-writer")
        if len(incoming) != 1:
            barriers.add("producer-count")
        if shared:
            barriers.add("shared-store")
        if f.feedback:
            barriers.add("read-modify-write")
        if cold:
            barriers.add("cold-invalidation")
        regions.append(dict(function=f.name, receiver=receiver,
                            producers={funcs[k].name: sorted(names[v] for v in incoming[k])
                                       for k in sorted(incoming)},
                            stores=sorted(names[v] for v in f.writes),
                            shared=sorted(names[v] for v in shared),
                            unresolved=sorted(names[v] for v in unresolved),
                            invalidators=sorted(funcs[k].name for k in cold),
                            feedback=sorted([[names[v], w, m] for v, w, m in f.feedback], key=str),
                            barriers=sorted(barriers)))
    return dict(schema="g6lc-owner-screen-1", functions=len(funcs),
                multi_receiver=sum(len(calls[i]) > 1 for i in funcs),
                barriers=Counter(reason for row in regions for reason in row["barriers"]),
                regions=regions)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("dump", type=Path)
    parser.add_argument("report", type=Path)
    args = parser.parse_args()
    with args.dump.open() as stream:
        report = analyze(stream)
    args.report.write_text(json.dumps(report, indent=2) + "\n")
    print(report["functions"], len(report["regions"]), report["barriers"])
