#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Compare all scheduled FP groups with the original archive on mixed lane masks."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

from g6lc_fp_regions import FUNCTION
from g6lc_jit_lzc import OWNERSHIP_DUMP, OWNERSHIP_RECEIPT, compiler_slots, digest
from g6lc_owners import analyze
from g6lc_scheduled_groups import CALL, DOWNSTREAM, collect, divider_code, divider_pairs, emit_group


def stimulus(groups):
    members = sorted({v for sites in groups.values() for site in sites
                      for v in re.findall(r"vlSymsp->TOP\.(\w+)", site.body)})
    for member in members:
        name = member.split("__DOT__")[-1]
        dst = "vlSymsp->TOP." + member
        if name == "eng_rst_n":
            value = "step % 97 != 0"
        elif name.endswith("_iv"):
            value = "valid"
        elif name.endswith("_mod"):
            value = "gen() & 1U"
        elif name.endswith("_op"):
            value = "gen() & 15U"
        elif name.endswith("_rnd"):
            value = "gen() & 7U"
        elif name == "i_fma__operands_i":
            for i in range(3):
                yield f"{dst}[{i}] = gen();"
            continue
        elif "_ops__" in name:
            value = "gen()"
        else:
            raise ValueError(name)
        yield f"{dst} = {value};"


def divider_probe(model, lines, decls, body):
    _, pairs, fields = divider_pairs(model, lines)
    header, = model.glob("*divsqrt_th_32__pi13.h")
    widths = {name: int(msb) + 1 for msb, name in
              re.findall(r"Data/\*(\d+):0\*/ (\w+);", header.read_text())}
    widths["in_ready_o"] = 1
    names = set()
    calls = []
    for i, (obj, first, second) in enumerate(pairs):
        names.update(CALL.fullmatch(s)[1] for s in (first, second))
        calls.extend([first, second])
        body.append(f"if ((step / 6) % 9 == {i} && step % 6 == 0) {{")
        for _, name in fields:
            body.append(f"vlSymsp->{obj}.{name} = random64() & 0x{(1<<widths[name])-1:x}ULL;")
        body.append("}")
        body.append(f"if (step % 37 == {i}) vlSymsp->{obj}.in_ready_o ^= 1U;")
    for path in model.glob("*divsqrt_th_32__pi13*__?.cpp"):
        for m in FUNCTION.finditer(path.read_text()):
            if m[1] in names:
                decls.append(m[0].split(" {", 1)[0].replace("VL_INLINE_OPT ", "") + ";")
    body.extend(["#ifdef ORIGINAL", *calls, "#else", divider_code(pairs, fields, False), "#endif"])
    for obj, _, _ in pairs:
        body.extend(f"record(vlSymsp->{obj}.{name});" for _, name in fields)


def harness(model, regions, divider):
    root, = model.glob("*root__DepSet*__14.cpp")
    lines = root.read_text().splitlines()
    definitions = {m[1]: m[0] for path in model.glob("*__?.cpp")
                   if re.search(r"pi1[567]__|lzc__W33_M1", path.name)
                   for m in FUNCTION.finditer(path.read_text())}
    slots, _ = compiler_slots(regions)
    groups = collect(lines, definitions, regions, slots)
    stores = {r["function"]: r["stores"] for r in regions}
    # Changes in the schedule must fail closed, not silently merge across a call.
    broken = lines.copy()
    broken.insert(groups["fma", "produce"][3].line, "        unrelated();")
    try:
        collect(broken, definitions, regions, slots)
    except ValueError:
        pass
    else:
        raise AssertionError("accepted intervening work")
    decls, body = [], []
    for (family, stage), sites in groups.items():
        original = "\n".join(site.call for site in sites)
        fast = (original if (family, stage) == ("nc", "consume")
                else emit_group(family, stage, sites, False))
        body.extend(["#ifdef ORIGINAL", original, "#else", fast, "#endif"])
        for site in sites:
            name = CALL.fullmatch(site.call)[1]
            decls.append(definitions[name].split(" {", 1)[0].replace("VL_INLINE_OPT ", "") + ";")
            fields = DOWNSTREAM[stage] if stage in DOWNSTREAM else stores[name]
            body.extend(f"record({site.obj}.{field});" for field in fields)
    if divider:
        divider_probe(model, lines, decls, body)
    fma = groups["fma", "produce"][0].obj
    return f"""
#include "fma.h"
#include "Vtb_g6lc_apu_vgsys.h"
#include "Vtb_g6lc_apu_vgsys__Syms.h"
#include <cstring>
#include <random>
{chr(10).join(decls)}
template<class T> void record(const T& field) {{
    if (std::fwrite(&field, sizeof field, 1, stdout) != 1) std::abort();
}}
int main() {{
    Vtb_g6lc_apu_vgsys a("a"), b("b");
    std::mt19937 gen(2026);
    auto random64 = [&]() {{ const uint64_t high = gen(); return (high << 32) | gen(); }};
    for (unsigned step = 0; step < 8192; ++step) {{
        auto* vlSymsp = ((step / 79) & 1 ? a : b).rootp->vlSymsp;
        unsigned valid = step % 8 < 3 ? 0 : step % 8 == 3 ? ~0U :
                         step % 8 == 4 ? 1U << ((step / 8) % 32) : gen();
        {chr(10).join(stimulus(groups))}
        if (step % 113 == 0) {{
            {fma}.__PVT__rounded_abs ^= 1U;
            g6lc_round_valid = false;
        }}
        if (step % 131 == 0) {{
            {fma}.__VdfgTmp_h4c468f83__0[2] ^= 0x1000U;
            g6lc_invalidate();
            g6lc_fp_invalidate();
        }}
        {chr(10).join(body)}
    }}
}}
"""


def check(model, arms, owners):
    if (digest(owners.read_bytes()) != OWNERSHIP_DUMP
            or digest((model.parent / "model.sha").read_bytes()) != OWNERSHIP_RECEIPT):
        raise ValueError("unreviewed test closure")
    with owners.open() as stream:
        root, = arms.glob("memo-*root__DepSet*__14.cpp")
        divider = "dsq_mask" in root.read_text()
        code = harness(model, analyze(stream)["regions"], divider)
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    common = [model / n for n in ("verilated.o", "verilated_dpi.o", "verilated_timing.o",
                                   "verilated_threads.o", "Vtb_g6lc_apu_vgsys__ALL.a")]
    objects = sorted(p for p in arms.glob("memo-*.o") if "root__DepSet" not in p.name)
    with tempfile.TemporaryDirectory() as tmp:
        modes = ["original", "grouped", "lost-lane", "lost-cold"]
        if divider:
            modes.append("lost-divider-write")
        for mode in modes:
            text = code
            if mode == "lost-lane":
                text = text.replace("g6lc_mask_fma & (1U << 31)", "false")
            if mode == "lost-cold":
                text = text.replace(" || !g6lc_round_valid", "")
            if mode == "lost-divider-write":
                text = text.replace(" || !entry.previous.same(before)", "")
            if mode.startswith("lost") and text == code:
                raise ValueError("missing mutation target")
            Path(tmp, "groups.cpp").write_text(text)
            extra = ["-DORIGINAL"] if mode == "original" else objects
            subprocess.run([os.environ["CXX"], "-O2", "-std=gnu++17", "-march=native",
                            "-fcoroutines", "-DVL_TIME_CONTEXT", "-I", arms, "-I", model,
                            "-I", include, "-I", include / "vltstd", "groups.cpp", *extra,
                            *common, "-pthread", "-latomic", "-o", "groups"], cwd=tmp, check=True)
            data = subprocess.check_output([Path(tmp, "groups")])
            if mode == "original":
                reference = data
            if not data or len(data) != len(reference) or (data == reference) == mode.startswith("lost"):
                raise AssertionError(f"{mode} unexpected differential result")
            print(mode, len(data), digest(data), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("model", "arms", "owners"):
        parser.add_argument(key, type=lambda p: Path(p).resolve())
    args = parser.parse_args()
    check(args.model, args.arms, args.owners)
