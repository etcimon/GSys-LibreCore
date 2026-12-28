# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Etienne Cimon
"""Index sv-timing boards into one open task per profile and module.

The input is a source-level board, not a live-instance proof. Keep direct
port connections, path IDs, and uncertainty rather than inventing endpoint
joins. Output goes to stdout; the original reports are the evidence.
"""
import argparse
from collections import defaultdict
import hashlib
import json
from pathlib import Path


def index_board(path):
    raw = path.read_bytes()
    report = json.loads(raw)
    budget = report["budget_fo4"]
    modules = {m["id"]: m for m in report["modules"]}
    local = defaultdict(list)
    within_budget = set()
    callers = defaultdict(list)
    stitches = defaultdict(list)
    bubbles = defaultdict(list)

    for row in report["paths"]:
        name = modules[row["module_id"]]["name"]
        if row["total_fo4"] > budget or row.get("multi_cycle"):
            local[name].append(row)
        else:
            within_budget.add(name)

    for edge in report.get("instances", []):
        callers[edge["child_type"]].append(edge)

    for row in report.get("cross_module_paths", []):
        if row["total_fo4"] > budget:
            for name in {row["parent_module"], row["child_module"]}:
                stitches[name].append(row)

    for row in report.get("stage_bubbles", []):
        bubbles[row["module"]].append(row)

    declared = {m["name"]: m["file"] for m in modules.values()}
    measured = within_budget | local.keys()
    tasks = []
    for name in sorted(local.keys() | stitches.keys() | bubbles.keys()):
        paths = sorted(local[name], key=lambda row: (-row["total_fo4"], row["path_id"]))
        tasks.append({
            "id": f"{path.stem}:{name}",
            "owner": name,
            "source": declared.get(name),
            "state": "triage",
            "local_paths": paths,
            "caller_edges": callers[name],
            "stitch_candidates": stitches[name],
            "stage_bubbles": bubbles[name],
        })

    return {
        "board": path.name,
        "sha256": hashlib.sha256(raw).hexdigest(),
        "versions": report["versions"],
        "budget_fo4": budget,
        "skipped_files": report.get("skipped_files", []),
        # --all-modules records a selector, not a module named '*'.
        "requested_not_declared": sorted(
            set(report.get("modules_requested", [])) - {"*"} - declared.keys()
        ),
        "declared_without_local_paths": sorted(declared.keys() - measured),
        "tasks": tasks,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("boards", type=Path, nargs="+")
    args = parser.parse_args()
    print(json.dumps({
        "scope": "structural triage only; confirm instance reachability, "
                 "port/field-local joins, and latency before editing",
        "boards": [index_board(path) for path in args.boards],
    }, indent=2))


if __name__ == "__main__":
    main()
