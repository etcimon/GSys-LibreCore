#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Exercise the actual FMA JIT hit path, including clobbered outputs and partial writes."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

from g6lc_jit_lzc import BODY, prepare_fma, split_fma


def check(model, arms):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        files = sorted(model.glob("*fma__pi15*__?.cpp"))
        compact = (arms / "full.bc").exists()
        rewrite = prepare_fma(files, root, compact)
        for name in ("fma.h", "kernel.cpp"):
            if (root / name).read_bytes() != (arms / name).read_bytes():
                raise ValueError(f"wrong FMA build: {name}")
        site = next(m for m in BODY.finditer(files[0].read_text()) if "VL_SHIFTR_WWI(100" in m[0])
        scheduled, original = split_fma(site[0])
        cached = rewrite(site, "jitmemo").removeprefix(scheduled)
        # Keep all the real stores but bypass the unrelated scheduler prefix.
        test = """
#include "fma.h"
#include <cstdint>
#include <cstring>
#include <random>
extern void (*g6lc_eval)(const void*, void*);
struct Lane : FmaKey, FmaResult {};
static void reference(Lane* vlSelf) {
""" + original + """
static void memoized(Lane* vlSelf) {
""" + cached + """
int main() {
    std::mt19937 gen(12345);
    for (unsigned i = 0; i < 65536; ++i) {
        Lane ref{};
        for (int w = 0; w < 3; ++w)
            ref.__PVT__inp_pipe_operands_q__BRA__95__03a0__KET__[w] = gen();
        ref.__Vcellout__i_class_inputs__info_o = gen() & 0xffffffU;
        ref.__PVT__inp_pipe_op_q = i & 255;
        ref.__PVT__inp_pipe_op_mod_q = (i >> 8) & 3;
        ref.__PVT__inp_pipe_rnd_mode_q = (i >> 10) & 63;
        for (unsigned carry = 0; carry != 2; ++carry) {
            ref.__VdfgTmp_h4c468f83__0[2] = carry << 12;
            reference(&ref);
            for (unsigned rep = 0; rep < 4; ++rep) {
                Lane actual = ref;
                if (rep == 2) {
                    // Change the other pipeline stage and toggle equivalent non-RDN modes.
                    actual.__PVT__inp_pipe_op_q ^= 0xf0U;
                    actual.__PVT__inp_pipe_op_mod_q ^= 2U;
                    auto& rnd = actual.__PVT__inp_pipe_rnd_mode_q;
                    rnd ^= 0x38U;
                    if ((rnd & 7U) != 2U) rnd = (rnd & 0x38U) | ((rnd & 7U) == 0U);
                    reference(&actual);
                    if (!(COMPARE)) return 88;
                }
                auto& out = static_cast<FmaResult&>(actual);
                std::memset(&out, rep ? 0xa5 : 0x5a, sizeof(out));
                actual.__VdfgTmp_h4c468f83__0[2] = carry << 12;
                memoized(&actual);
                // Compare fields, never structure padding.
                if (!(COMPARE)) return 86;
            }
        }
    }
}
"""
        writes = set(re.findall(r"vlSelf->(\w+(?:\[\d+U\])?)\s*=(?!=)", original))
        if len(writes) != 19:
            raise ValueError("unexpected FMA destination set")
        test = test.replace("COMPARE", " && ".join(f"ref.{w} == actual.{w}" for w in sorted(writes)))
        include = Path(os.environ["VERILATOR_ROOT"]) / "include"
        libs = subprocess.check_output(["llvm-config", "--ldflags", "--libs", "orcjit", "native",
                                        "bitreader"], text=True).split()
        for mutant in (False, True):
            source = test
            if mutant:
                source = (source.replace("IData(key.carry) << 30", "0U") if compact else
                          source.replace("key.carry == last.key.carry", "true"))
                assert source != test
            (root / "probe.cpp").write_text(source)
            subprocess.run([os.environ["CXX"], "-O3", "-std=c++17", "-march=native",
                            "-I", include, "-I", include / "vltstd", "probe.cpp",
                            arms / "jitmemo-engine.o", *libs, "-o", "probe"], cwd=root, check=True)
            status = subprocess.run([root / "probe"]).returncode
            if status != (86 if mutant else 0):
                raise ValueError((mutant, status))
        print("524288 FMA checks passed; missing carry-key mutation detected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("arms", type=Path)
    args = parser.parse_args()
    check(args.model.resolve(), args.arms.resolve())
