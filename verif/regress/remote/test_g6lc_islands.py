#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Exercise the generated multi-store wrapper and the trained ORC shift/add kernel."""
from collections import Counter
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from g6lc_islands import TOKEN, analyze, chains, live_fields, wrapper


def check(arms):
    region = "t = x; y = t; vlSelf->z = y; x = y;"
    names = ["t", "y", "vlSelf->z", "x"]
    outside = "alias(&y); " + region
    assert live_fields(["x"], names, region, Counter(TOKEN.findall(outside))) == (1, 2, 3)
    assert live_fields(["x"], names, region, Counter(TOKEN.findall(region + " use(t);"))) == (0, 2, 3)
    def store(dest, reads, rhs):
        return (f"    // VL_EPOCH {dest} ops{'.ADD' * 20} {reads}\n"
                f"    vlSelf->{dest} = {rhs};\n    // VL_EPOCH_END\n")

    first = store("x", "x y", "vlSelf->x + vlSelf->y")
    tail = store("z", "x", "vlSelf->x << 1U") + store("x", "z", "vlSelf->z + 3U")
    types = {"vlSelf->" + k: "IData" for k in "xyz"}
    group, = chains(first + tail)
    inputs, outputs, (_, _, steps), _ = analyze(group, types)
    assert inputs == ["vlSelf->x", "vlSelf->y"] and outputs == ["vlSelf->x", "vlSelf->z"]
    assert len(list(chains(first + "    observable();\n" + tail))) == 2
    bad, = chains(first.replace("x y\n", "x\n") + tail)
    assert analyze(bad, types) is None
    text = wrapper(0, 999, inputs, outputs, "")
    variants = {"normal": text, "lost_key": text.replace(" && in1 == vlSelf->y", ""),
                "lost_store": text.replace("vlSelf->z = result.v1;", "")}
    source = """
#include "expr.h"
#include <random>
struct State { IData x, y, z; };
struct Result999 { IData v0, v1; };
unsigned evaluations;
Result999 island999(IData a0, IData a1) {
    ++evaluations;
    IData v0, v1;
""" + "\n".join(steps) + "\nreturn {v0, v1};\n}\n"
    for name, block in variants.items():
        source += f"void {name}(State* vlSelf) {block}\n"

    # Pin the independent arithmetic oracle to the reviewed trained signature.
    records = json.loads((arms / "sites.json").read_text())
    mult = next(r for r in records if r["outputs"][0].endswith("f_mul17x16_sa__2206__p0"))
    if mult["stores"] != 9 or len(mult["outputs"]) != 9:
        raise ValueError("unexpected partial-product group")
    live = mult.get("live", list(range(9)))
    if 8 not in live:
        raise ValueError("lost externally consumed product")
    partial = "\n".join(f"if (p.v{j} != QData(ch & (3U << {2*j})) * w) return 3;"
                        for j in live if j < 8)
    source += """
int main() {
    std::mt19937 gen(2026);
    bool key = false, store = false;
    for (unsigned i = 0; i < 131072; ++i) {
        State s{i / 8, i / 4, 0xdeadbeefU}, a = s, b = s;
        unsigned want = 2U * (s.x + s.y);
        normal(&s);
        if (s.z != want || s.x != want + 3U) return 1;
        lost_key(&a);
        lost_store(&b);
        key |= a.x != s.x;
        store |= b.z != s.z;
        SData ch = gen();
        IData w = gen() & 0x1ffffU;
        auto p = islandMULT(ch, w);
        QData total = QData(ch) * w;
        if (p.v8 != total) return 2;
        PARTIAL_CHECKS
    }
    return key && store && evaluations == 32768 + 16384 + 32768 ? 0 : 4;
}
""".replace("islandMULT", f"island{mult['island']}").replace("PARTIAL_CHECKS", partial)
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    libs = subprocess.check_output(["llvm-config", "--ldflags", "--libs", "orcjit", "native",
                                    "bitreader"], text=True).split()
    with tempfile.TemporaryDirectory() as tmp:
        Path(tmp, "stress.cpp").write_text(source)
        subprocess.run([os.environ["CXX"], "-O3", "-std=gnu++17", "-I", include,
                        "-I", include / "vltstd", "-I", arms, "stress.cpp", arms / "fast-engine.o",
                        *libs, "-o", "stress"], cwd=tmp, check=True)
        subprocess.run([Path(tmp, "stress")], check=True)
    print("131072 ORC products and feedback/replay steps passed; both mutants detected")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
