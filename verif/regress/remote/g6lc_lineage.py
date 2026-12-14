#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Rank optimized DFG origin context on sampled C++ assignment lines."""
import argparse
from collections import Counter, defaultdict
from contextlib import closing
import json
from pathlib import Path
import re
import sqlite3
import subprocess

from g6lc_carry import analyze, exposure, route_exposure
from g6lc_hotpath_ingest import digest
from g6lc_sentinel_dataflow import dataflow_index
from g6lc_sentinel_execution import checked_coverage, text_identity


def spans(lines, graphs, marker="VL_ORIGINS"):
    active = None
    for number, line in enumerate(lines, 1):
        stripped = line.strip()
        if stripped.startswith(f"// {marker} "):
            if active is not None:
                raise ValueError("nested origins")
            active = set()
            for entry in stripped.split()[2:]:
                filename, vertex, op, width = entry.split(":")
                sha, nodes = graphs[filename]
                node = nodes[int(vertex)]
                if marker == "VL_ROUTES" and op not in ("SEL", "CONCAT"):
                    raise ValueError("unexpected routing origin")
                if marker == "VL_WINDOWS" and op not in ("MUX", "SHIFTL", "SHIFTR", "SHIFTRS"):
                    raise ValueError("unexpected window origin")
                if node["op"] != op or node.get("bits") != int(width):
                    raise ValueError("snapshot type or width changed")
                active.add((sha, int(vertex), op, int(width)))
            if not active:
                raise ValueError("empty origin list")
        elif stripped == f"// {marker}_END":
            if not active:
                raise ValueError("unmatched end marker")
            active = None
        elif active:
            yield number, tuple(sorted(active))
    if active:
        raise ValueError("unterminated origin")


def packed_writes(sha, nodes):
    """Index non-overlapping partial drivers by destination, not generated name."""
    for dst, var in nodes.items():
        if var["op"] != "VARPACKED" or len(var["inputs"]) < 2:
            continue
        fields = []
        for edge in var["inputs"]:
            if len(edge) != 3 or edge[1] not in nodes:
                break
            slot, src, start = edge
            width = nodes[src].get("bits", 0)
            if width <= 0 or start < 0 or start + width > var["bits"]:
                break
            fields.append((start, start + width, slot, src))
        else:
            fields.sort()
            if (len({f[2] for f in fields}) != len(fields)
                    or any(a[1] > b[0] for a, b in zip(fields, fields[1:]))):
                continue
            lanes = defaultdict(list)
            for start, end, _, src in fields:
                # An unaligned transfer needs adjacent EData words. Do not
                # confuse an aligned wide copy with bit carry across words.
                if start % 32 and start // 32 != (end - 1) // 32:
                    lanes[end - start].append((src, start))
            for width, members in lanes.items():
                if len(members) < 2:
                    continue
                yield (sha, dst, width), dict(operation="packed_write",
                    destination=var["name"], destination_bits=var["bits"],
                    offsets=[start for _, start in members],
                    drivers=[dict(vertex=src, op=nodes[src]["op"], file=nodes[src]["file"],
                                  line=nodes[src]["line"]) for src, _ in members])


def packed_context(single, shared, banks, mnemonics=None):
    """Charge one line once, keeping multi-bank locations out of the ranking."""
    owners = defaultdict(set)
    for key, bank in banks.items():
        for driver in bank["drivers"]:
            owners[key[0], driver["vertex"]].add(key)
    weights = Counter()
    ops = defaultdict(Counter)
    ambiguous = outside = 0
    for counts, multi in ((single, False), (shared, True)):
        for origin, period in counts.items():
            refs = origin if multi else (origin,)
            hits = {key for sha, vertex, _, _ in refs for key in owners.get((sha, vertex), ())}
            if not hits:
                outside += period
            elif len(hits) > 1:
                ambiguous += period
            else:
                key = hits.pop()
                weights[key] += period
                if mnemonics is not None:
                    ops[key].update(mnemonics[refs])
    return dict(ambiguous_period=ambiguous, other_marked_period=outside,
                ranked=[dict(snapshot=sha, vertex=dst, lane_bits=width,
                             period=weights[sha, dst, width], mnemonics=dict(ops[sha, dst, width]),
                             **banks[sha, dst, width])
                        for sha, dst, width in sorted(banks, key=lambda k: (-weights[k], k))])


def source_index(model, receipt, elf, control, banks=None, paths=None, word_bits=32,
                 inherited=None, windows=None, window_lines=None):
    expected = {}
    for line in receipt.read_text().splitlines():
        sha, name = line.split("  ", 1)
        path = (model / name).resolve()
        if path in expected or digest(path) != sha:
            raise ValueError("duplicate or stale source in receipt")
        expected[path] = sha
    if elf.resolve() not in expected or not any(p.suffix == ".cpp" for p in expected):
        raise ValueError("unbound executable")
    units = {p for p in model.iterdir() if p.suffix in (".cpp", ".h")}
    if (not {p.resolve() for p in units}.issubset(expected)
            or {p.name for p in units} != {p.name for p in control.iterdir()
                                         if p.suffix in (".cpp", ".h")}):
        raise ValueError("incomplete emission or control")
    for path in units:
        stripped = re.sub(r"^ *// VL_(?:ORIGINS|ROUTES|WINDOWS)(?:_END| .*)\n", "",
                          path.read_text(), flags=re.M)
        if stripped != (control / path.name).read_text():
            raise ValueError("lineage changed emitted source: " + path.name)
    graphs = {}
    for path, sha in expected.items():
        if path.name.endswith("_sentinel_dfg.json"):
            raw = json.loads(path.read_bytes())
            if (raw["schema"] != "v3-sentinel-dfg-1" or not raw["phase"].endswith("-optimized")
                    or path.name in graphs):
                raise ValueError("expected unique post-optimization snapshots")
            nodes = {node["id"]: node for node in raw["vertices"]}
            if len(nodes) != len(raw["vertices"]):
                raise ValueError("duplicate snapshot vertex")
            graphs[path.name] = sha, nodes
            if paths is not None:
                plans = {}
                paths.update(((sha, v), p) for v, p in analyze(nodes, word_bits, plans).items())
                if windows is not None:
                    windows.update(((sha, v), p) for v, p in plans.items())
            if banks is not None:
                banks.update(packed_writes(sha, nodes))
                for r in dataflow_index(raw)["regions"]:
                    if r["operation"] != "shared_addends":
                        continue
                    banks[sha, r["vertex"], r["lane_bits"]] = dict(
                        operation=r["operation"], common=r["common"], varying=r["varying"],
                        drivers=[dict(vertex=v, op="ADD", file=nodes[v]["file"],
                                      line=nodes[v]["line"]) for v in r["members"]])
    index = {}
    for path in expected:
        if path.suffix == ".cpp":
            with path.open() as stream:
                for kind, target in (("VL_ORIGINS", index), ("VL_ROUTES", inherited),
                                     ("VL_WINDOWS", window_lines)):
                    if target is None:
                        continue
                    stream.seek(0)
                    for line, origins in spans(stream, graphs, kind):
                        target[str(path), line] = origins
    if not index:
        raise ValueError("no marked assignments")
    return index


def attribute(samples, locations, index, mnemonics=None, *, overlap=None):
    if len(samples) != len(locations):
        raise ValueError("addr2line cardinality mismatch")
    unique, groups, outside = Counter(), Counter(), 0
    for (_, weight, *ops), location in zip(samples, locations):
        path, _, number = location.partition(" (discriminator ")[0].rpartition(":")
        origins = index.get((path, int(number))) if number.isdecimal() else None
        if not origins:
            outside += weight
            continue
        if overlap is not None and (path, int(number)) in overlap:
            outside += weight
            continue
        if mnemonics is not None:
            mnemonics[origins][ops[0]] += weight
        if len(origins) == 1:
            unique[origins[0]] += weight
        else:
            # This is co-emission, not evidence that the compiler fused the operations.
            groups[origins] += weight
    return unique, groups, outside


def window_context(windows, samples, lines, window_lines, mapped):
    single, shared, outside = attribute(samples, lines, window_lines)
    weights = Counter()
    periods = Counter()
    for counts, multi in ((single, False), (shared, True)):
        for origin, period in counts.items():
            refs = origin if multi else (origin,)
            hits = [(sha, v) for sha, v, _, _ in refs if (sha, v) in windows]
            if len(hits) != 1:
                periods["ambiguous" if hits else "other_marked"] += period
                continue
            key = hits[0]
            weights[key] += period
            periods[windows[key]["op"]] += period
    if sum(periods.values()) + outside != mapped:
        raise ValueError("non-conserving window attribution")
    return dict(static_counts=dict(Counter(p["op"] for p in windows.values())),
                periods=dict(periods), outside_period=outside, marked_lines=len(window_lines),
                scope="dynamic window context, not actual words read; overlaps other views",
                top_unique=[dict(snapshot=sha, vertex=v, period=w, **windows[sha, v])
                            for (sha, v), w in weights.most_common(20)])


def rank(model, receipt, elf, native, capture, event, control, debug_elf=None, word_bits=32):
    debug = debug_elf or elf
    if debug != elf and text_identity(debug) != text_identity(elf):
        raise ValueError("debug image .text address or bytes differ")
    banks = {}
    paths = {}
    inherited = {}
    windows, window_lines = {}, {}
    index = source_index(model, receipt, debug, control, banks=banks, paths=paths,
                         word_bits=word_bits, inherited=inherited, windows=windows,
                         window_lines=window_lines)
    image = digest(elf)
    with closing(sqlite3.connect(capture.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("ATTACH DATABASE ? AS host", (native.resolve().as_uri() + "?mode=ro",))
        if db.execute("SELECT sha256 FROM host.image").fetchall() != [(image,)]:
            raise ValueError("native image mismatch")
        coverage = checked_coverage(db, "main", [image], event)
        samples = db.execute("""SELECT addr,period,mnem FROM sample
                                JOIN host.insns USING(addr,func_addr) WHERE event=? ORDER BY addr""",
                             (event,)).fetchall()
    lines = subprocess.check_output(["addr2line", "-e", debug], text=True,
                                    input="".join(f"{row[0]:x}\n" for row in samples)).splitlines()
    mnemonics = defaultdict(Counter)
    unique, groups, outside = attribute(samples, lines, index, mnemonics)
    if sum(unique.values()) + sum(groups.values()) + outside != coverage["mapped"]:
        raise ValueError("non-conserving origin attribution")
    demand = exposure(paths, unique, groups, sum(coverage.values()))
    routes = route_exposure(paths, unique, groups, sum(coverage.values()))
    boundary = route_exposure(paths, unique, groups, sum(coverage.values()), boundary=True)
    route_ops = defaultdict(Counter)
    indirect, multiple, unmatched = attribute(samples, lines, inherited, route_ops)
    _, _, exclusive_outside = attribute(samples, lines, inherited, overlap=index)
    histogram = Counter()
    for ops in route_ops.values():
        histogram.update(ops)
    lowered = route_exposure(paths, indirect, multiple, sum(coverage.values()))
    if (sum(histogram.values()) + unmatched != coverage["mapped"]
            or sum(lowered["periods"].values()) + unmatched != coverage["mapped"]
            or any(sum(view["periods"].values()) + outside != coverage["mapped"]
                   for view in (demand, routes, boundary))):
        raise ValueError("non-conserving demand attribution")
    return dict(elf=image, debug_elf=digest(debug), receipt=digest(receipt), capture=digest(capture), event=event,
                bit_demand=dict(word_bits=word_bits, epoch_proven=False, **demand),
                bit_routes=routes,
                route_boundary_context=boundary,
                dynamic_windows=window_context(windows, samples, lines, window_lines, coverage["mapped"]),
                inherited_routes=dict(marked_lines=len(inherited), outside_period=unmatched,
                                      overlap_period=exclusive_outside - unmatched,
                                      exclusive_period=coverage["mapped"] - exclusive_outside,
                                      mnemonics=dict(histogram),
                                      scope="inherited locations only; overlaps other views", **lowered),
                bank_context=packed_context(unique, groups, banks, mnemonics),
                coverage=coverage, marked_lines=len(index), outside_period=outside,
                single_period=sum(unique.values()), shared_period=sum(groups.values()),
                top_single=unique.most_common(30), top_shared=groups.most_common(30),
                scope="DWARF line context only; inherited AST locations do not prove native fusion")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for field in ("model", "receipt", "elf", "native", "capture", "control"):
        parser.add_argument("--" + field, type=Path, required=True)
    parser.add_argument("--event", default="instructions:u")
    parser.add_argument("--word-bits", type=int, default=32, help="analysis granularity (EData: 32)")
    parser.add_argument("--debug-elf", type=Path, help="receipt-bound debug twin with identical .text")
    print(json.dumps(rank(**vars(parser.parse_args())), indent=2))
