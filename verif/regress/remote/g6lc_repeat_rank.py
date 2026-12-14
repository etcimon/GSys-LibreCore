#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Screen repeated direct state against sampled cost, never authorize suppression."""
import argparse
from contextlib import closing
import json
from pathlib import Path
import sqlite3

from g6lc_family_plan import generated_name
from g6lc_hotpath_ingest import digest
from g6lc_sentinel_execution import checked_coverage, folded_entries


def observations(lines, functions):
    results = {}
    for line in lines:
        if not line.startswith("REPEAT "):
            continue
        _, name, *counts = line.split()
        samples, repeated, stable = map(int, counts)
        if (name not in functions or name in results
                or not 0 <= stable <= repeated <= samples):
            raise ValueError("unexpected, duplicate or inconsistent repeat observation")
        if samples:
            results[name] = (samples, repeated, stable)
    if not results:
        raise ValueError("no sampled observations")
    return results


def screen(rows, aliases, results, total, event, functions):
    targets = {"instructions:u": {"30pct_remaining": 70},
               "cycles:u": {"2x": 50, "5x": 80, "10x": 90}}[event]
    ranked = []
    for addr, symbol, weight in rows:
        names = {generated_name(n) for n in [symbol, *aliases.get(addr, [])]}
        if not names.issubset(results):
            continue
        # A folded address has no lane-specific distribution. Use the least
        # stable observed definition, not the printed name or an alias sum.
        fraction = min(results[n][2] / results[n][0] for n in names)
        partial = any(functions[n]["omitted"] or functions[n]["indirect"] for n in names)
        ranked.append(dict(addr=addr, definitions=sorted(names), self_pct=100 * weight / total,
                           known_gaps=partial, stable_fraction=fraction,
                           proxy_pct=100 * weight * fraction / total))
    matched = sum(r["self_pct"] for r in ranked)
    proxy = sum(r["proxy_pct"] for r in ranked)
    return dict(matched_pct=matched, stable_proxy_pct=proxy,
                no_known_gap_proxy_pct=sum(r["proxy_pct"] for r in ranked if not r["known_gaps"]),
                required_fraction={key: cost / proxy if proxy else None for key, cost in targets.items()},
                ranked=sorted(ranked, key=lambda r: -r["proxy_pct"]),
                scope="Cross-build direct-state screen only. Not a speedup, proof or runtime control.")


def rank(native, capture, elf, probe, manifest, event):
    functions = json.loads(manifest.read_bytes())["functions"]
    results = observations(probe.read_text().splitlines(), functions)
    with closing(sqlite3.connect(capture.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("ATTACH DATABASE ? AS host", (native.resolve().as_uri() + "?mode=ro",))
        image = [r[0] for r in db.execute("SELECT sha256 FROM host.image")]
        if image != [digest(elf)]:
            raise ValueError("wrong sampled executable")
        total = sum(checked_coverage(db, "main", image, event).values())
        rows = db.execute("""SELECT f.addr,f.name,s.weight FROM sampled_function s
            JOIN host.functions f ON s.func_addr=f.addr WHERE s.event=?""", (event,))
        output = screen(rows, folded_entries(db), results, total, event, functions)
    output.update(elf_sha256=image[0], capture_sha256=digest(capture), event=event,
                  probe_sha256=digest(probe), manifest_sha256=digest(manifest),
                  observed_functions=len(results))
    return output


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("native", "capture", "elf", "probe", "manifest"):
        parser.add_argument("--" + key, type=Path, required=True)
    parser.add_argument("--event", choices=("instructions:u", "cycles:u"), default="instructions:u")
    print(json.dumps(rank(**vars(parser.parse_args())), indent=2))
