#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Map sampled generated definitions to a Lua-selected native compilation family."""
import argparse
from collections import Counter, defaultdict
from contextlib import closing
import json
from pathlib import Path
import re
import sqlite3

from g6lc_hotpath_ingest import digest
from g6lc_hyp8_tuning import OUTPUT, _model_inputs
from g6lc_sentinel_execution import checked_coverage, cohort, folded_entries
from g6lc_tuning_policy import select_policy


def generated_name(symbol):
    # A flat Itanium identifier, not a substring of its parameter types.
    match = re.match(r"_Z([1-9][0-9]{0,5})", symbol)
    if not match:
        return None
    end = match.end() + int(match[1])
    return symbol[match.end():end] if end < len(symbol) and "." not in symbol else None


def measure(db, schema, event, owners, sites, selected):
    weights = Counter()
    fanout = Counter()
    aliases = folded_entries(db, schema)
    for addr, name, weight in db.execute(f"""
            SELECT f.addr,f.name,s.weight FROM {schema}.sampled_function s
            JOIN host.functions f ON f.addr=s.func_addr WHERE s.event=?""", (event,)):
        matches = owners.get(generated_name(name), ())
        if addr in aliases and any(owners.get(generated_name(alias), ()) != matches
                                   for alias in aliases[addr]):
            weights["ambiguous"] += weight
            continue
        if len(matches) != 1:
            weights["ambiguous" if matches else "outside"] += weight
            continue
        obj = matches[0]
        weights[obj] += weight
        if sites[addr] > 1:
            fanout[obj] += weight
    return dict(selected_period=sum(weights[o] for o in selected),
                repeated_site_period=sum(fanout[o] for o in selected),
                ambiguous_period=weights["ambiguous"], outside_period=weights["outside"],
                object_period={o: weights[o] for o in selected})


def overlay_context(model, classes, command, names):
    """Validate both formats of the packed-tiled receipt. Never equate hits with cost."""
    root = model / OUTPUT
    if not root.exists():
        return {}, None
    path = root / "manifest.json"
    receipt = json.loads(path.read_bytes())
    identity = receipt["identity"]
    if (identity["verilatorCommand"] != command
            or identity["inputs"][classes.name] != digest(classes)
            or not set(receipt["counts"]).issubset(names)
            or {name + ".cpp" for name in receipt["counts"]} !=
               {key for key in receipt["outputs"] if key.endswith(".cpp")}):
        raise ValueError("overlay belongs to a different model")
    for key, expected in receipt["outputs"].items():
        if not key.endswith(".cpp") and (Path(key).name != key or digest(root / key) != expected):
            raise ValueError(f"stale overlay dependency: {key}")
    hits = {}
    for name, counts in receipt["counts"].items():
        if isinstance(counts, list):
            if len(counts) != 2:
                raise ValueError("invalid legacy overlay counts")
            counts = dict(zip(("packed-rows", "tiled-columns"), counts))
        if not isinstance(counts, dict) or any(type(n) is not int or n < 0 for n in counts.values()):
            raise ValueError("invalid overlay counts")
        source = name + ".cpp"
        if (digest(model / source) != identity["inputs"][source]
                or digest(root / source) != receipt["outputs"][source]):
            raise ValueError(f"stale overlay source: {source}")
        hits[name + ".o"] = {k: n for k, n in counts.items() if n}
    return hits, digest(path)


def partition(objects, hits, weights=None):
    """Charge a mixed translation unit once, not once per matched pass."""
    rows = {}
    for obj in objects:
        signature = "+".join(sorted(hits.get(obj, {}))) or "<no-overlay>"
        row = rows.setdefault(signature, dict(objects=0, hits=Counter()))
        row["objects"] += 1
        row["hits"].update(hits.get(obj, {}))
        if weights is not None:
            row["containing_object_period"] = row.get("containing_object_period", 0) + weights[obj]
    return rows


def choose_objects(report, target):
    """Freeze membership on the training side; the holdout only scores the set."""
    if not 1 <= target <= 100:
        raise ValueError("family coverage must be 1..100 percent")
    training = report["training"]
    weights = training["object_period"]
    chosen = []
    cumulative = 0
    for obj in sorted(weights, key=lambda key: (-weights[key], key)):
        chosen.append(obj)
        cumulative += weights[obj]
        if 100 * cumulative >= target * training["selected_period"]:
            break
    report["family_target_pct"] = target
    report["objects"] = chosen
    for key in ("training", "validation"):
        if key in report:
            row = report[key]
            period = sum(row["object_period"][obj] for obj in chosen)
            row["chosen_period"] = period
            row["chosen_event_pct"] = 100 * period / sum(row["coverage"].values())


def family_plan(model, prefix, plugin, native, capture, elf, event, family, holdout=None,
                family_pct=None):
    classes, cmd, rtl, names = _model_inputs(model, prefix)
    _, policy = select_policy(prefix, cmd, plugin, rtl)
    groups = policy.get("symbolGroups", {})
    selected = [n + ".o" for n in names if "__Slow" not in n
                and cohort(n.split("__DepSet_")[0], groups) == family]
    if family not in groups or not selected:
        raise ValueError("no unambiguous fast classes for requested family")
    hits, manifest = overlay_context(model, classes, cmd, names)
    report = dict(family=family, policy=policy, objects=selected, classes_sha256=digest(classes),
                  recipe_sha256=digest(model / f"{prefix}__verFiles.dat"),
                  overlay_sha256=manifest, fast_partition=partition(selected, hits))
    if not any((native, capture, elf, holdout)):
        if family_pct is not None:
            raise ValueError("cannot rank objects without samples")
        return report
    if not all((native, capture, elf)):
        raise ValueError("measured plans require --native, --capture and --elf")
    owners = defaultdict(list)
    definition = re.compile(rb"^(?:VL_INLINE_OPT )?void ([A-Za-z_]\w*)\([^()\n]*\) \{", re.M)
    hashes = {}
    for obj in selected:
        path = (model / OUTPUT if obj in hits else model) / (obj[:-2] + ".cpp")
        hashes[path.name] = digest(path)
        for match in definition.finditer(path.read_bytes()):
            owners[match[1].decode("ascii")].append(obj)
    report.update(sources=hashes, elf_sha256=digest(elf), event=event)
    with closing(sqlite3.connect(":memory:")) as db:
        db.execute("ATTACH DATABASE ? AS host", (native.resolve().as_uri() + "?mode=ro",))
        if db.execute("SELECT sha256 FROM host.image").fetchall() != [(report["elf_sha256"],)]:
            raise ValueError("control executable differs from indexed image")
        sites = Counter(row[0] for row in db.execute("""
            SELECT target_addr FROM host.calls UNION ALL SELECT target_addr FROM host.tail_jumps"""))
        for schema, path in (("training", capture), ("validation", holdout)):
            if not path:
                continue
            sha = digest(path)
            if schema == "validation" and sha == report["training"]["sha256"]:
                raise ValueError("holdout requires a distinct capture")
            db.execute(f"ATTACH DATABASE ? AS {schema}", (path.resolve().as_uri() + "?mode=ro",))
            coverage = checked_coverage(db, schema, [report["elf_sha256"]], event)
            result = measure(db, schema, event, owners, sites, selected)
            if not result["selected_period"] and schema == "training":
                raise ValueError("no sampled definitions for requested family")
            result.update(sha256=sha, coverage=coverage,
                          partition=partition(selected, hits, result["object_period"]),
                          event_pct=100 * result["selected_period"] / sum(coverage.values()))
            report[schema] = result
    if family_pct is not None:
        choose_objects(report, family_pct)
    return report


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("model", "plugin", "native", "capture", "elf", "make"):
        parser.add_argument("--" + key, type=Path, required=key in ("model", "plugin"))
    parser.add_argument("--prefix", required=True)
    parser.add_argument("--family", required=True)
    parser.add_argument("--event", default="instructions:u")
    parser.add_argument("--holdout", type=Path)
    parser.add_argument("--family-pct", type=int, help="smallest set covering this %% of family samples")
    options = vars(parser.parse_args())
    make = options.pop("make")
    report = family_plan(**options)
    if not make:
        print(json.dumps(report, indent=2))
        return
    if "training" not in report:
        parser.error("a static inventory cannot select optimization targets")
    # A fresh scratch Mdir is required: the original link target is rebuilt.
    with make.open("x") as out:
        out.write("G6LC_FAMILY_OBJECTS := " + " ".join(report["objects"]) + "\n")
        out.write("$(G6LC_FAMILY_OBJECTS): private override OPT_FAST += $(G6LC_FAMILY_FLAGS)\n")
        out.write(".PHONY: g6lc_force_family\n$(G6LC_FAMILY_OBJECTS): g6lc_force_family\n")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
