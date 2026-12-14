#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Stream V3DfgOptimizer dumps by source locus without materializing their graphs."""
import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path


def scan(path, phases):
    # dumpSentinelDfg emits one vertex per line, and dense snapshot-local IDs.
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        header = stream.readline()
        sha.update(header)
        meta = json.loads(header.rstrip() + b"]}")
        if meta["schema"] != "v3-sentinel-dfg-1" or meta["vertices"]:
            raise ValueError(f"unexpected DFG header: {path}")
        counts = phases[meta["phase"].strip()]
        count = 0
        comma = False
        for line in stream:
            sha.update(line)
            data = line.rstrip()
            if data == b"]}":
                if comma or stream.read(1):
                    raise ValueError(f"invalid DFG trailer: {path}")
                break
            if count and not comma:
                raise ValueError(f"missing vertex separator: {path}")
            comma = data.endswith(b",")
            node = json.loads(data[:-1] if comma else data)
            if node["id"] != count:
                raise ValueError(f"nonsequential vertex {count}: {path}")
            counts[node["file"], node["line"], node["op"]] += 1
            count += 1
        else:
            raise ValueError(f"incomplete DFG: {path}")
    return dict(module=meta["module"], phase=meta["phase"], vertices=count, sha256=sha.hexdigest())


def census(paths, limit):
    if not paths or limit < 1:
        raise ValueError("expected snapshots and a positive limit")
    phases = defaultdict(Counter)
    snapshots = {}
    for path in paths:
        info = scan(path, phases)
        if info["sha256"] in snapshots:
            raise ValueError(f"duplicate snapshot: {path}")
        snapshots[info["sha256"]] = info
    summary = {}
    for phase, counts in phases.items():
        sources = defaultdict(Counter)
        for (source, _, op), n in counts.items():
            sources[source][op] += n
        summary[phase] = dict(vertices=sum(counts.values()), sources=sources,
                              top=[dict(file=f, line=line, op=op, vertices=n)
                                   for (f, line, op), n in counts.most_common(limit)])
    return dict(snapshots=snapshots, phases=summary,
                evidence="Independent static phase counts, not identity, survival or native work")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", type=Path, nargs="+")
    parser.add_argument("--limit", type=int, default=20)
    args = parser.parse_args()
    print(json.dumps(census(args.paths, args.limit), indent=2))
