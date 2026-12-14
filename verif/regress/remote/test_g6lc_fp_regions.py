#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Stress the generated cast/noncomp pairs against unmodified scheduled bodies."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

from g6lc_fp_regions import DEST, FUNCTION


def probe(model, arms, family, cell, clobber):
    files = sorted(model.glob(f"*{family}*__?.cpp"))
    unit = next(p for p in files if "___nba_sequent" in p.read_text())
    instance = next(re.finditer(rf"\b(TOP__\w+__{cell});",
                                next(model.glob("*__Syms.h")).read_text()))[1]
    methods = []
    for label, path in (("ref", unit), ("opt", arms / ("jitmemo-" + unit.name))):
        matches = [m for m in FUNCTION.finditer(path.read_text()) if instance in m[1]]
        if len(matches) != 2:
            raise ValueError(f"expected one producer and consumer for {family}")
        for stage, match in enumerate(matches):
            methods.append(match[0].replace(match[1], f"{label}{stage}"))
    original, optimized = "\n".join(methods[:2]), "\n".join(methods[2:])
    if original.count("VL_STOP_MT(") != optimized.count("VL_STOP_MT("):
        raise ValueError("assertion count changed")
    fields = sorted(set(DEST.findall(original)))
    compare = " && ".join(f"a.{w} == b.{w}" for w in fields)
    stimulus = []
    for member in sorted(set(re.findall(r"vlSymsp->TOP\.(\w+)", original))):
        key = member.split("__DOT__")[-1]
        value = "gen()"
        if key == "eng_rst_n":
            value = "step % 97 != 0"
        elif key.endswith("_iv"):
            value = "(gen() & 1U) ? 255U : 0U"
        elif key.endswith("_rnd"):
            value = "gen() & 7U"
        elif key.endswith("_mod"):
            value = "gen() & 1U"
        elif key.endswith("_op"):
            value = "gen() & 15U"
        elif "_ops__" not in key:
            raise ValueError(key)
        stimulus.append(f"        x->TOP.{member} = y->TOP.{member} = {value};")
    declarations = "\n".join(re.findall(r"^extern const .*;", unit.read_text(), re.M))
    return f"""
#include "fma.h"
#include "Vtb_g6lc_apu_vgsys.h"
#include "Vtb_g6lc_apu_vgsys__Syms.h"
#include <random>
{declarations}
{original}
{optimized}
int main() {{
    Vtb_g6lc_apu_vgsys baseline("base"), candidate("candidate");
    auto* x = baseline.rootp->vlSymsp;
    auto* y = candidate.rootp->vlSymsp;
    auto& a = x->{instance};
    auto& b = y->{instance};
    std::mt19937 gen(2026);
    for (unsigned step = 0; step < 131072; ++step) {{
{chr(10).join(stimulus)}
        if (step % 43 == 0) {{
            a.{clobber} = b.{clobber} = gen();
            g6lc_fp_invalidate();
        }}
        ref0(&a); opt0(&b);
        if (!({compare})) return 86;
        ref1(&a); opt1(&b);
        if (!({compare})) return 87;
    }}
}}
"""


def check(model, arms):
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    common = [model / name for name in ("verilated.o", "verilated_dpi.o", "verilated_timing.o",
                                         "verilated_threads.o", "Vtb_g6lc_apu_vgsys__ALL.a")]
    with tempfile.TemporaryDirectory() as tmp:
        for family, cell, output in (("cast_multi__pi16", "i_cvt", "__PVT__int_result"),
                                     ("noncomp__pi17", "i_nc", "__PVT__result_d")):
            source = probe(model, arms, family, cell, output)
            for mutant in ("none", "cold", "transfer"):
                text = source
                if mutant == "cold":
                    text = text.replace("g6lc_fp_invalidate();", "")
                elif mutant == "transfer":
                    text = text.replace(" || (vlSelf->__PVT__inp_pipe_valid_q & 2U)", "")
                if mutant != "none" and text == source:
                    raise ValueError("missing mutation target")
                Path(tmp, "pair.cpp").write_text(text)
                subprocess.run([os.environ["CXX"], "-O3", "-std=gnu++17", "-march=native",
                                "-fcoroutines", "-DVL_TIME_CONTEXT", "-I", arms, "-I", model,
                                "-I", include, "-I", include / "vltstd", "pair.cpp", *common,
                                "-pthread", "-latomic", "-o", "pair"], cwd=tmp, check=True)
                status = subprocess.run([Path(tmp, "pair")]).returncode
                allowed = {"none": (0,), "cold": (87,), "transfer": (86, 87)}
                if status not in allowed[mutant]:
                    raise ValueError((family, mutant, status))
            print(family, "131072 paired steps passed; cold and transfer mutations detected")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("arms", type=Path)
    args = parser.parse_args()
    check(args.model.resolve(), args.arms.resolve())
