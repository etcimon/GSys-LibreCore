#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Differential and mutation harness for producer-epoch divider, two-step SRAM and raster FMA."""
import argparse
import os
from pathlib import Path
import re
import subprocess
import tempfile

from g6lc_jit_lzc import OWNERSHIP_DUMP, OWNERSHIP_RECEIPT, compiler_slots, digest
from g6lc_max_groups import (CALL, METHOD, divsqrt_plan, emit_divsqrt_blocks,
                             emit_rast_fma_blocks, emit_sram_blocks, rast_fma_plan,
                             sram_plan, verify_family_ownership)
from g6lc_owners import analyze
from g6lc_scheduled_groups import DOWNSTREAM, collect, emit_group
from test_g6lc_scheduled_groups import stimulus


def fail_closed_checks(model, lines, definitions, regions, slots, cold_map):
    for target in (
        collect(lines, definitions, regions, slots)["fma", "produce"][2].line,
        sram_plan(model, lines, cold_map["tc_sram__"])[0][2][5].line,
        divsqrt_plan(model, lines, cold_map["fpnew_divsqrt_th_32__pi13"])["blocks"][0][3][0],
        rast_fma_plan(model, lines, cold_map["fpnew_fma__pi12"])["stage0"][0] + 1,
    ):
        broken = lines.copy()
        broken.insert(target, "        intervening_work();")
        try:
            collect(broken, definitions, regions, slots)
            sram_plan(model, broken, cold_map["tc_sram__"])
            divsqrt_plan(model, broken, cold_map["fpnew_divsqrt_th_32__pi13"])
            rast_fma_plan(model, broken, cold_map["fpnew_fma__pi12"])
        except ValueError:
            continue
        raise AssertionError(f"schedule split at line {target} did not fail closed")


def build_harness(model, owners):
    cold_map = verify_family_ownership(owners)
    with owners.open() as stream:
        regions = analyze(stream)["regions"]
    root, = model.glob("*root__DepSet*__14.cpp")
    lines = root.read_text().splitlines()
    definitions = {m[1]: m[0] for path in model.glob("*.cpp") if "Slow" not in path.name
                   for m in METHOD.finditer(path.read_text())}
    slots, _ = compiler_slots(regions)
    fail_closed_checks(model, lines, definitions, regions, slots, cold_map)

    fp_groups = collect(lines, definitions, regions, slots)
    dplan = divsqrt_plan(model, lines, cold_map["fpnew_divsqrt_th_32__pi13"])
    sram_blocks, _, _ = sram_plan(model, lines, cold_map["tc_sram__"])
    rplan = rast_fma_plan(model, lines, cold_map["fpnew_fma__pi12"])
    stores = {r["function"]: r["stores"] for r in regions}

    proto_names = set()
    body = []

    # 1. Divider stimulus + all 5 scheduled stages in order
    b_seq01, b_seq2, b_seq3, b_seq4, b_comb = dplan["blocks"]
    dsq_edits = emit_divsqrt_blocks(lines, dplan, False)
    for blk in dplan["blocks"]:
        for _, fn, _ in blk:
            proto_names.add(fn)

    # Stimulate divider external inputs (dq_ops, dq_iv, dq_op, fp_iss_q, fp_kind_q) and cold resets
    dsq_ext = sorted({v for i in range(9)
                      for fn in (b_seq2[i][1], b_seq3[i][1])
                      for v in re.findall(r"vlSymsp->TOP\.(\w+)", definitions[fn])
                      if not v.startswith("_") and v != "name"})
    dsq_stim = []
    for member in dsq_ext:
        tail = member.split("__DOT__")[-1]
        if tail == "eng_rst_n":
            continue
        if tail == "dq_iv":
            dsq_stim.append(f"vlSymsp->TOP.{member} = (step % 16 == 1) ? 0xffU : 0U;")
        elif tail == "fp_iss_q":
            dsq_stim.append(f"vlSymsp->TOP.{member} = (step % 16 == 2) ? 1U : 0U;")
        elif tail == "fp_kind_q":
            dsq_stim.append(f"vlSymsp->TOP.{member} = 1U;")
        else:
            dsq_stim.append(f"if (step % 16 <= 2) vlSymsp->TOP.{member} = gen();")

    # 2. SRAM stimulus: exercise cycle-T write to r_addr_q followed by cycle-(T+1) idle hold!
    sram_edits = emit_sram_blocks(sram_blocks, False)
    sram_stim = ["vlSymsp->TOP.tb_g6lc_apu_vgsys__DOT__rst_ni = (step % 109 != 0);"]
    for b_idx, sites in enumerate(sram_blocks):
        for k, site in enumerate(sites):
            fn = CALL.fullmatch(site.call)[1]
            proto_names.add(fn)
            fbody = definitions[fn].split("    // Body\n", 1)[1]
            ext_vars = sorted(set(re.findall(r"vlSymsp->TOP\.(\w+)", fbody)))
            for ev in ext_vars:
                if ev.endswith(("rst_ni", "eng_rst_n")):
                    continue
                if "req" in ev:
                    # Pattern: read at phase 0 (sets r_addr_q), write SAME addr at phase 1, idle at phases 2..5!
                    sram_stim.append(f"vlSymsp->TOP.{ev} = (((step + {k}) % 6) < 2) ? 3U : 0U;")
                elif "we" in ev:
                    sram_stim.append(f"vlSymsp->TOP.{ev} = (((step + {k}) % 6) == 1) ? 3U : 0U;")
                elif "be" in ev:
                    sram_stim.append(f"if (((step + {k}) % 6) == 1)"
                                     f" std::memset(&vlSymsp->TOP.{ev}, int(gen() | 1U), sizeof(vlSymsp->TOP.{ev}));")
                elif "addr" in ev:
                    # Keep in-bounds (<32) across phase 0 (read sets r_addr_q) and phase 1 (write hits r_addr_q).
                    sram_stim.append(f"if (((step + {k}) % 6) == 0)"
                                     f" vlSymsp->TOP.{ev} = ((step / 6 + {k}) & 7U);")
                elif "wdata" in ev:
                    sram_stim.append(f"if (((step + {k}) % 6) == 1) {{"
                                     f" unsigned w = gen();"
                                     f" std::memcpy(&vlSymsp->TOP.{ev}, &w, sizeof(w) < sizeof(vlSymsp->TOP.{ev}) ? sizeof(w) : sizeof(vlSymsp->TOP.{ev})); }}")

    # 3. Rasterizer FMA stimulus
    rast_edits = emit_rast_fma_blocks(rplan, False)
    for stage in ("stage0", "lzc", "stage1"):
        for line in rplan[stage][1]:
            proto_names.add(CALL.fullmatch(line)[1])
    rast_stim = []
    for k, (ops, op, mod) in enumerate(rplan["ext_inputs"]):
        rast_stim.append(f"if ((step + {k}) % 4 == 0) {{"
                         f" vlSymsp->TOP.{ops}[0U] = gen(); vlSymsp->TOP.{ops}[1U] = gen(); vlSymsp->TOP.{ops}[2U] = gen();"
                         f" vlSymsp->TOP.{op} = gen() & 15U; vlSymsp->TOP.{mod} = gen() & 1U; }}")

    # Emit all scheduled stages in exact NBA line order
    all_blocks = []
    for (family, stage), sites in fp_groups.items():
        orig = "\n".join(s.call for s in sites)
        fast = orig if (family, stage) == ("nc", "consume") else emit_group(family, stage, sites, False)
        for s in sites:
            proto_names.add(CALL.fullmatch(s.call)[1])
        all_blocks.append((sites[0].line, orig, fast))

    # Divider blocks
    all_blocks.append((b_seq01[0][0], "\n".join(lines[x[0]] for x in b_seq01), dsq_edits[0][2]))
    all_blocks.append((b_seq2[0][0], "\n".join(lines[x[0]] for x in b_seq2), "\n".join(lines[x[0]] for x in b_seq2)))
    all_blocks.append((b_seq3[0][0], "\n".join(lines[x[0]] for x in b_seq3), dsq_edits[1][2]))
    all_blocks.append((b_seq4[0][0], "\n".join(lines[x[0]] for x in b_seq4), dsq_edits[2][2]))
    all_blocks.append((b_comb[0][0], "\n".join(lines[x[0]] for x in b_comb), dsq_edits[3][2]))

    # SRAM blocks
    for sites, sedit in zip(sram_blocks, sram_edits):
        all_blocks.append((sites[0].line, "\n".join(s.call for s in sites), sedit[2]))

    # Raster FMA blocks
    for stage, redit in zip(("stage0", "lzc", "stage1"), rast_edits):
        all_blocks.append((rplan[stage][0], "\n".join(rplan[stage][1]), redit[2]))

    all_blocks.sort(key=lambda x: x[0])
    for _, orig, fast in all_blocks:
        body.extend(["#ifdef ORIGINAL", orig, "#else", fast, "#endif"])

    # Record outputs across ALL four families!
    records = []
    for (family, stage), sites in fp_groups.items():
        for site in sites:
            name = CALL.fullmatch(site.call)[1]
            fields = DOWNSTREAM[stage] if stage in DOWNSTREAM else stores[name]
            records.extend(f"record({site.obj}.{field});" for field in fields)
    for obj in dplan["receivers"]:
        for _, fname in dplan["seq_fields"] + dplan["comb_fields"] + dplan["pre_fields"]:
            records.append(f"record(vlSymsp->{obj}.{fname});")
    for sites in sram_blocks:
        for site in sites:
            for out_f in site.outputs:
                records.append(f"record(vlSymsp->{site.receiver}.{out_f});")
    for obj in rplan["receivers"]:
        for f in rplan["fields"]:
            records.append(f"record(vlSymsp->{obj}.{f});")
        records.append(f"record(vlSymsp->{obj}__i_lzc.__PVT__cnt_o);")
        records.append(f"record(vlSymsp->{obj}__i_lzc.__PVT__empty_o);")

    decls = [definitions[n].split(" {", 1)[0].replace("VL_INLINE_OPT ", "") + ";"
             for n in sorted(proto_names)]
    fma0 = fp_groups["fma", "produce"][0].obj
    dsq0 = "vlSymsp->" + dplan["receivers"][0]
    sram0 = "vlSymsp->" + sram_blocks[2][0].receiver
    rast0 = "vlSymsp->" + rplan["receivers"][0]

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
    for (unsigned step = 0; step < 2048; ++step) {{
        auto* vlSelf = ((step / 67) & 1 ? a : b).rootp;
        auto* vlSymsp = vlSelf->vlSymsp;
        unsigned valid = step % 8 < 3 ? 0 : step % 8 == 3 ? ~0U :
                         step % 8 == 4 ? 1U << ((step / 8) % 32) : gen();
        {chr(10).join(stimulus(fp_groups))}
        {chr(10).join(dsq_stim)}
        {chr(10).join(sram_stim)}
        {chr(10).join(rast_stim)}
        if (step % 113 == 0) {{
            {fma0}.__PVT__rounded_abs ^= 1U;
            g6lc_round_valid = false;
            {dsq0}.__PVT__x_pa_fpu_dp__DOT__ex2_result ^= 1U;
            g6lc_dsq_invalidate();
            {sram0}.sram[0][0] ^= 0xffU;
            g6lc_sram_invalidate();
            {rast0}.__VdfgTmp_h4c468f83__0[2] ^= 0x1000U;
            g6lc_rast_invalidate();
        }}
        if (step % 131 == 0) {{
            {fma0}.__VdfgTmp_h4c468f83__0[2] ^= 0x1000U;
            g6lc_invalidate();
            g6lc_fp_invalidate();
        }}
        unsigned g6lc_dsq_seq_mask = 0, g6lc_rast_mask = 0;
        {chr(10).join(body)}
        {chr(10).join(records)}
    }}
}}
"""


def check(model, arms, owners):
    if (digest(owners.read_bytes()) != OWNERSHIP_DUMP
            or digest((model.parent / "model.sha").read_bytes()) != OWNERSHIP_RECEIPT):
        raise ValueError("unreviewed test closure")
    code = build_harness(model, owners)
    include = Path(os.environ["VERILATOR_ROOT"]) / "include"
    common = [model / n for n in ("verilated.o", "verilated_dpi.o", "verilated_timing.o",
                                  "verilated_threads.o", "Vtb_g6lc_apu_vgsys__ALL.a")]
    objects = sorted(p for p in arms.glob("memo-*.o") if "root__DepSet" not in p.name)
    mutations = {
        "original": None,
        "max-grouped": None,
        "lost-sram-sync": ("g6lc_sram_dirty[2] = (!vlSymsp->TOP.tb_g6lc_apu_vgsys__DOT__i_dut__DOT__gen_on__DOT__eng_rst_n) ? 0xffffffffffffffULL : req_mask;",
                           "g6lc_sram_dirty[2] = 0ULL;"),
        "lost-dsq-epoch": ("g6lc_dsq_slots[0].seq_settled = false;\n            g6lc_dsq_slots[0].comb_settled = false;",
                           ""),
        "lost-rast-key": (" || g6lc_rast_slots[0].key != k", ""),
        "lost-cold": (" || !g6lc_round_valid", ""),
    }
    with tempfile.TemporaryDirectory() as tmp:
        for mode, mut in mutations.items():
            text = code
            if mut is not None:
                if mut[0] not in text:
                    raise ValueError(f"missing mutation target for {mode}")
                text = text.replace(mut[0], mut[1], 1)
            Path(tmp, "harness.cpp").write_text(text)
            extra = ["-DORIGINAL"] if mode == "original" else objects
            subprocess.run([os.environ["CXX"], "-O2", "-std=gnu++17", "-march=native",
                            "-fcoroutines", "-DVL_TIME_CONTEXT", "-I", arms, "-I", model,
                            "-I", include, "-I", include / "vltstd", "harness.cpp", *extra,
                            *common, "-pthread", "-latomic", "-o", "harness"], cwd=tmp, check=True)
            data = subprocess.check_output([Path(tmp, "harness")])
            if mode == "original":
                reference = data
            is_mut = mode.startswith("lost-")
            if not data or len(data) != len(reference) or (data == reference) == is_mut:
                raise AssertionError(f"{mode} unexpected differential result")
            print(mode, len(data), digest(data), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("model", "arms", "owners"):
        parser.add_argument(key, type=lambda p: Path(p).resolve())
    args = parser.parse_args()
    check(args.model, args.arms, args.owners)
