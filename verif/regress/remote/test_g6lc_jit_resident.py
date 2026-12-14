#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Differentially drive generated FMA producer/consumer pairs under frequent transfers."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile


def pair(path, prefix):
    text = path.read_text()
    methods = []
    for stage in (0, 1):
        match = re.search(rf"^VL_INLINE_OPT void \w+__i_fma__{stage}\([^\n]+\) \{{\n"
                          r".*?VL_DEBUG_IF[^\n]+\n(.*?)^}", text, re.M | re.S)
        if not match:
            raise ValueError("expected paired functions")
        body = re.sub(r"vlSymsp->TOP\.\w+__(eng_rst_n|operands_i|fma_iv|fma_op|fma_mod)\b",
                      r"stim.\1", match[1])
        if "vlSymsp" in body:
            raise ValueError("unmapped stimulus")
        methods.append(f"void {prefix}{stage}(Lane* vlSelf) {{\n{body}}}\n")
    return "".join(methods)


def check(model, arms):
    unit = next(model.glob("*pi15__DepSet_hc6b12aa2__0.cpp"))
    reference = pair(unit, "ref")
    fields = sorted(set(re.findall(r"vlSelf->(\w+(?:\[\d+U\])?)\s*=(?!=)", reference)))
    if len(fields) != 28:
        raise ValueError(f"unexpected destinations: {fields}")
    equal = " && ".join(f"a.{field} == b.{field}" for field in fields)
    prelude = """
#include "fma.h"
#include <random>
extern void (*g6lc_eval)(const void*, void*);
struct Lane : FmaKey, FmaResult {
    CData __PVT__inp_pipe_valid_q, __PVT__inp_pipe_is_boxed_q;
};
struct {
    IData eng_rst_n, fma_iv, fma_mod, fma_op;
    VlWide<3> operands_i;
} stim;
"""
    driver = """
int main() {
    Lane baseline[2]{}, candidate[2]{};
    std::mt19937 gen(921);
    for (unsigned i = 0; i < 131072; ++i) {
        const auto owner = (i / 37) % 2;
        auto& a = baseline[owner];
        auto& b = candidate[owner];
        stim.eng_rst_n = i % 89 != 0;
        stim.fma_iv = gen() & 1U;
        stim.fma_mod = gen() & 1U;
        stim.fma_op = gen() & 15U;
        for (unsigned w = 0; w < 3; ++w) stim.operands_i[w] = gen();
        if (i % 43 == 0) {
            // Model a cold writer replacing owned results before a hold.
            a.__PVT__special_result = b.__PVT__special_result = gen();
            a.__VdfgTmp_h4c468f83__0[2] = b.__VdfgTmp_h4c468f83__0[2] = gen() & 8191U;
            g6lc_invalidate();
        }
        ref0(&a); opt0(&b);
        if (!(EQUAL)) return 86;
        ref1(&a); opt1(&b);
        if (!(EQUAL)) return 87;
    }
}
""".replace("EQUAL", equal)
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    libs = subprocess.check_output(["llvm-config", "--ldflags", "--libs", "orcjit", "native",
                                    "bitreader"], text=True).split()
    with tempfile.TemporaryDirectory() as tmp:
        for mode in ("memo", "jitmemo"):
            optimized = pair(arms / f"{mode}-{unit.name}", "opt")
            for mutant in (False, True):
                source = prelude + reference + optimized + driver
                if mutant:
                    source = source.replace("g6lc_invalidate();", "")
                Path(tmp, "pair.cpp").write_text(source)
                link = [arms / "jitmemo-engine.o", *libs] if mode == "jitmemo" else []
                subprocess.run([os.environ["CXX"], "-O3", "-march=native", "-std=c++17",
                                "-I", arms, "-I", include, "-I", include / "vltstd", "pair.cpp",
                                *link, "-o", "pair"], cwd=tmp, check=True)
                rc = subprocess.run([Path(tmp, "pair")]).returncode
                if rc != (87 if mutant else 0):
                    raise ValueError((mode, mutant, rc))
            print(mode, "131072 pairs passed; cold writer mutation detected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("arms", type=Path)
    args = parser.parse_args()
    check(args.model.resolve(), args.arms.resolve())
