#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Emit and screen scalar assignment epochs. No scheduling or DFG-ID inference."""
import argparse
from collections import Counter
from contextlib import closing
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import subprocess

from g6lc_family_plan import generated_name
from g6lc_hotpath_ingest import digest
from g6lc_sentinel_execution import checked_coverage, folded_entries


MARK = re.compile(r"^ *// VL_EPOCH(?:_END| .*)\n", re.M)
SITE = re.compile(r"^( +)// VL_EPOCH (\w+) (ops(?:\.\w+)*)([ \w]*)\n"
                  r"(\1vlSelf->\2\s*=[^;{}]+;\n)\1// VL_EPOCH_END\n", re.M)
BODY = re.compile(r"^VL_INLINE_OPT void (\w+___nba_\w+)\(\w+\* vlSelf\) \{\n(.*?)^}",
                  re.M | re.S)


def cached(lhs, inputs, assignment):
    # Save live-ins BEFORE the store (including feedback); always replay the
    # store, even when a different process has overwritten the destination.
    keys = [f"vlSelf->{name}" for name in inputs]
    tests = " || ".join(f"k{i} != {key}" for i, key in enumerate(keys))
    saves = "".join(f"k{i} = {key};\n" for i, key in enumerate(keys))
    return ("{\nstatic thread_local bool valid = false;\n"
            "static thread_local uint64_t result = 0;\n"
            + "".join(f"static thread_local uint64_t k{i} = 0;\n" for i in range(len(keys)))
            + f"if (!valid || {tests}) {{\n{saves}{assignment}"
            + f"result = vlSelf->{lhs};\nvalid = true;\n"
            + f"}} else {{\nvlSelf->{lhs} = result;\n}}\n}}\n")


def analyze(text, unit, functions, apply=False):
    def body(match):
        name, source = match.groups()
        if name in functions:
            raise ValueError("ambiguous emitted function")
        sites, epochs = [], Counter()
        functions[name] = sites
        offset = 0
        segment = match.start(2)
        for site in SITE.finditer(source):
            if source[offset:site.start()].strip():
                epochs.clear()
                segment = match.start(2) + site.start()
            offset = site.end()
            _, lhs, operations, reads, statement = site.groups()
            keys = sorted(set(reads.split()))
            emitted = re.findall(r"vlSelf->(\w+)", statement)
            if emitted[0] != lhs or set(emitted[1:]) != set(keys):
                raise ValueError("AST and emitted operand sets differ")
            versions = [(key, epochs[key]) for key in keys]
            epochs[lhs] += 1
            if not (1 <= len(keys) <= 5 and operations.count(".") >= 10):
                continue
            # Building the key must not eagerly evaluate a conditional arm.
            guardable = ".COND" not in operations
            sites.append(dict(unit=unit, segment=segment, offset=match.start(2) + site.start(),
                              sha256=hashlib.sha256(statement.encode()).hexdigest(),
                              reads=versions, write=(lhs, epochs[lhs]), ops=operations,
                              guardable=guardable))
        if not apply or not sites:
            return match[0]
        selected = {s["offset"] - match.start(2) for s in sites if s["guardable"]}
        def replace(site):
            if site.start() not in selected:
                return site[0]
            return cached(site[2], sorted(set(site[4].split())), site[5])
        return match[0][:match.start(2) - match.start()] + SITE.sub(replace, source) + "}"
    return BODY.sub(body, text)


def generate(compiler, out, args, apply=False):
    """Only consume fresh output from the supplied compiler, not imported markers."""
    identity = digest(compiler)
    out.mkdir()
    base, marked = out / "base", out / "marked"
    for directory, flags in ((base, []), (marked, ["--dumpi-sentinelepoch", "1"])):
        subprocess.run([compiler, "--cc", *args, *flags, "--Mdir", directory], check=True)
    if digest(compiler) != identity:
        raise ValueError("compiler changed during emission")
    def files(directory):
        return {p.name for p in directory.iterdir() if p.suffix in (".h", ".cpp")}
    names = files(base)
    if not names or names != files(marked):
        raise ValueError("emission file sets differ")
    functions, units = {}, {}
    for name in sorted(names):
        original, annotated = base / name, marked / name
        text = annotated.read_text()
        if MARK.search(original.read_text()) or MARK.sub("", text) != original.read_text():
            raise ValueError("observer changed generated code: " + name)
        rewritten = analyze(text, name, functions, apply)
        units[name] = dict(base=digest(original), marked=digest(annotated))
        if rewritten != text:
            annotated.write_text(rewritten)
        units[name]["output"] = digest(annotated)
    eligible = sum(s["guardable"] for sites in functions.values() for s in sites)
    report = dict(compiler_sha256=identity, arguments=args, requested=apply,
                  applied=apply and eligible > 0, eligible=eligible, units=units,
                  functions=functions, scope="straight-line local versions only; zero is live-in")
    (out / "epochs.json").write_text(json.dumps(report, indent=2))
    return report


def screen(report, native, capture, elf, event):
    with closing(sqlite3.connect(capture.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("ATTACH DATABASE ? AS host", (native.resolve().as_uri() + "?mode=ro",))
        image = [row[0] for row in db.execute("SELECT sha256 FROM host.image")]
        if image != [digest(elf)]:
            raise ValueError("wrong profile ELF")
        total = sum(checked_coverage(db, "main", image, event).values())
        folded = folded_entries(db)
        context = []
        for addr, symbol, weight in db.execute("""
            SELECT f.addr,f.name,s.weight FROM sampled_function s JOIN host.functions f
            ON f.addr=s.func_addr WHERE s.event=?""", (event,)):
            group = {generated_name(n) for n in [symbol, *folded.get(addr, [])]}
            matches = [n for n in group if report["functions"].get(n)]
            if matches:
                context.append(dict(addr=addr, names=sorted(matches), pct=100 * weight / total,
                                    mixed=len(group) != len(matches)))
    return dict(event=event, image=image[0], capture=digest(capture),
                containing_function_pct=sum(r["pct"] for r in context),
                ranked=sorted(context, key=lambda r: -r["pct"]),
                scope="cross-build whole symbol context; no instruction or DFG attribution")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--compiler", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--apply", action="store_true")
    parser.add_argument("arguments", nargs=argparse.REMAINDER)
    options = parser.parse_args()
    if not options.arguments or options.arguments[0] != "--":
        parser.error("pass Verilator arguments after --")
    generate(options.compiler.resolve(), options.out.resolve(), options.arguments[1:], options.apply)
