#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Live coverage, exact numerical comparison and mirrored expression ORC timings."""
import argparse
from collections import Counter
import csv
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time

from g6lc_jit_expr import IMAGE, SITE, digest, extract


SESSIONS = ("ue_cpos_vec4arith_1", "ue_gpos_fsubocopy_1", "ue_cpos_compare_1", "ue_cpos_math450_1")


def screen():
    stmt = ("    // VL_EPOCH dst ops" + ".ADD" * 40 + " dst wide:words index\n"
            "    vlSelf->dst = vlSelf->dst ? vlSelf->words[vlSelf->index] : 0U;\n"
            "    // VL_EPOCH_END\n")
    types = dict(dst="IData", words="VlWide<3>", index="CData")
    kernel, inputs, _ = extract(SITE.fullmatch(stmt), types, {})
    assert kernel.rhs == "a0 ? a1[a2] : 0U" and inputs[0] == "vlSelf->dst" and not kernel.domain
    assert not extract(SITE.fullmatch(stmt.replace("0U;", "unknown();")), types, {})
    assert not extract(SITE.fullmatch(stmt.replace("wide:", "local:")), types, {})
    try:
        extract(SITE.fullmatch(stmt.replace("words index\n", "words\n")), types, {})
    except ValueError:
        return
    raise AssertionError("missing dynamic index was not detected")


def stress(arms):
    """Exercise the vector-trained receipt, including aliases of the same cache bucket."""
    guards = json.loads((arms / "guards.json").read_text())
    if guards != {"2": [[0, 1], 0]}:
        raise ValueError("stress fixture requires the vector-trained three-kernel plan")
    header = (arms / "expr.h").read_text()
    wrappers = re.findall(r"^inline \w+ fast\d+\(.*?return result; \}", header, re.M | re.S)
    if len(wrappers) != 3:
        raise ValueError("unexpected wrapper count")
    mutant = "\n".join(wrappers).replace(" fast", " bad").replace(" && e.tag == a0", "")
    mutant = mutant.replace("a0 == 0 && a1 == 0", "a0 == 0")
    code = """
#include "expr.h"
#include "expr.cpp"
#include <random>
""" + mutant + """
int main() {
    bool alias = false, guard = false;
    for (unsigned i = 0; i < 65536; ++i) {
        const SData x = i;
        if (fast0(x) != rhs0(x) || fast1(x) != rhs1(x)) return 1;
        if (bad0(x) != rhs0(x) || bad1(x) != rhs1(x)) alias = true;
    }
    std::mt19937 gen(2026);
    for (unsigned i = 0; i < 131072; ++i) {
        const CData due = i % 2 ? gen() & 31 : 0;
        const CData done = gen() & 1, tail = gen() & 31, head = gen() & 31, full = gen() & 1;
        VlWide<4> words;
        for (unsigned w = 0; w < 4; ++w) words[w] = gen();
        const auto want = rhs2(due, done, tail, head, words, full);
        if (fast2(due, done, tail, head, words, full) != want) return 2;
        if (bad2(due, done, tail, head, words, full) != want) guard = true;
    }
    return alias && guard ? 0 : 3;
}
"""
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    libs = subprocess.check_output(["llvm-config", "--ldflags", "--libs", "orcjit", "native",
                                    "bitreader"], text=True).split()
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, "stress.cpp").write_text(code)
        subprocess.run([os.environ["CXX"], "-O3", "-std=gnu++17", "-I", include,
                        "-I", include / "vltstd", "-I", arms, "stress.cpp", arms / "fast-engine.o",
                        *libs, "-o", "stress"], cwd=tmp, check=True)
        subprocess.run([Path(tmp, "stress")], check=True)
    print("two exhaustive 16-bit tables and 131072 wide steps passed; both mutants detected")


def run(args):
    screen()
    if digest(args.arms / "control") != IMAGE:
        raise ValueError("unexpected grouped control")
    if args.full and digest(args.full) != "0b4452f23f1c10d9f2a8a4afed0b56eea9c201d5e6ddcc59998c1dd2beb62f6e":
        raise ValueError("unexpected full-output island control")
    sites = json.loads((args.arms / "sites.json").read_text())
    guard_file = args.arms / "guards.json"
    guards = json.loads(guard_file.read_text()) if guard_file.exists() else {}
    args.out.mkdir()
    for session in SESSIONS:
        expected = None
        order = ["control", "fast"]
        if args.full:
            order.insert(1, "full")
        if args.native:
            order.append("native")
        for i, mode in enumerate(["shadow", *order, *reversed(order)]):
            path = args.out / f"{session}-{i}-{mode}"
            image = args.full if mode == "full" else args.arms / mode
            cmd = ["taskset", "-c", str(args.cpu), image, "+vec=" + session]
            if i:
                cmd = ["perf", "stat", "-x,", "-e", "instructions:u,cycles:u", "-o",
                       path.with_suffix(".stat"), "--", *cmd]
            start = time.monotonic_ns()
            proc = subprocess.run(cmd, cwd=args.tb, capture_output=True, timeout=180)
            elapsed = time.monotonic_ns() - start
            log = path.with_suffix(".log")
            log.write_bytes(proc.stdout)
            path.with_suffix(".stderr").write_bytes(proc.stderr)
            proc.check_returncode()
            work = re.findall(rb"^PASS tb_g6lc_apu_vgsys cases=(\d+) checks=(\d+) cycles=(\d+)",
                              proc.stdout, re.M)
            histogram = (b"ulp1=9 ulp2=0 maxulp=1 " if session == SESSIONS[-1]
                         else b"ulp1=0 ulp2=0 maxulp=0 ")
            if len(work) != 1 or min(map(int, work[0])) <= 0 or histogram not in proc.stdout:
                raise ValueError(f"invalid replay {path}")
            if not i:
                expected = proc.stdout
                visits = {int(k): int(v) for k, v in re.findall(rb"SITE (\d+) (\d+)", proc.stderr)}
                misses = {int(k): int(v) for k, v in re.findall(rb"KERNEL (\d+) (\d+)", proc.stderr)}
                calls = Counter()
                for idx, n in visits.items():
                    calls[sites[idx]["kernel"]] += n
                if set(misses) != {s["kernel"] for s in sites} or not calls:
                    raise ValueError("missing expression coverage")
                for site in sites:
                    k = site["kernel"]
                    guarded = str(k) in guards
                    if (not 0 <= misses[k] <= calls[k]
                            or ("island" not in site and not site["domain"] and not guarded
                                and misses[k] != calls[k])):
                        raise ValueError("invalid kernel counters")
                active = {sites[i].get("island", sites[i]["kernel"]) for i, n in visits.items() if n}
                print(session, "sites/kernels/calls/ORC", sum(n > 0 for n in visits.values()), len(active),
                      sum(calls.values()), sum(misses.values()), flush=True)
                continue
            if proc.stdout != expected:
                raise ValueError(f"output mismatch {path}")
            perf = {row[2]: int(row[0]) for row in csv.reader(path.with_suffix(".stat").open())
                    if len(row) > 2 and row[2] in ("instructions:u", "cycles:u")}
            init, = re.findall(rb"ORC init\+compile_ns=(\d+)", proc.stderr)
            row = dict(session=session, mode=mode, cycles=int(work[0][2]), init_ns=int(init),
                       elapsed_ns=elapsed, instructions=perf["instructions:u"], host=perf["cycles:u"],
                       image=digest(image), stdout=digest(log))
            path.with_suffix(".json").write_text(json.dumps(row) + "\n")
            print(mode, round(row["instructions"] / row["cycles"], 2), round(elapsed / 1e9, 3),
                  row["init_ns"], flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("arms", "tb", "out"):
        parser.add_argument(key, type=lambda p: Path(p).resolve())
    parser.add_argument("--cpu", type=int, required=True)
    parser.add_argument("--stress", action="store_true", help="also check the vector-trained kernels")
    parser.add_argument("--native", action="store_true", help="include AOT island control")
    parser.add_argument("--full", type=lambda p: Path(p).resolve(), help="full-output ORC island control")
    args = parser.parse_args()
    if args.stress:
        stress(args.arms)
    run(args)
