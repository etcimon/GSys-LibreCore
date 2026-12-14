#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Build isolated AOT/memo/LLVM ORC replay arms for the retained single-thread VGSYS image."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import hashlib
import os
from pathlib import Path
import re
import subprocess

from g6lc_fp_regions import extend
from g6lc_owners import analyze
from g6lc_scheduled_groups import grouped


BODY = re.compile(r"    // Init.*?\n}", re.S)
SOURCE = re.compile(r"vlSymsp->\w+\.\w+")
AUDIT = "6a78c254f669fd2c1360df93d79d23731c4de8c440ad61b645f34281f6f770fb"
BASE = "8a6f1572d1c2fe0ab91d80a9053d7706293af09e29d3b08cd3f8acfffa8d806c"
FMA_AUDIT = "aed1e1789253d39c47202c32b0187d9a4b6f46ed6e338740e3097472272b4a0e"
OWNERSHIP_RECEIPT = "798b9bcafa3f0df458f9579b35a4b980a971c335f045bdf529e6dbe160eb687c"
OWNERSHIP_DUMP = "51bc0f9edc616d5d7968515e03c01bb5e004a7b293c1050ef2bbe9275374b0fd"
COUNT = "vlSelf->__PVT__cnt_o"
EMPTY = "vlSelf->__PVT__empty_o"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def extract(body):
    sources = set(SOURCE.findall(body))
    normalized = SOURCE.sub("in", body)
    if len(sources) != 1 or digest(normalized.encode()) != AUDIT:
        raise ValueError("unreviewed input, operation or output in LZC body")
    return sources.pop(), normalized


def wrapper(match, mode):
    body = match.group()
    source, _ = extract(body)
    # One last-value slot per emitted function, not per shared kernel. Both stores
    # must run even on hits; the caller may have overwritten the destinations.
    start = f"""
    const unsigned long long key = {source}[0U] | (static_cast<unsigned long long>(
        {source}[1U]) << 32);
"""
    store = f"{COUNT} = result & 63U; {EMPTY} = result >> 6;"
    if mode in ("jit", "aot"):
        return start + "    const unsigned result = g6lc_eval(key);\n    " + store + "\n}"
    start += """
    static thread_local struct { bool valid; unsigned long long key; unsigned value; } last{};
    const bool hit = last.valid && key == last.key;
"""
    if mode in ("shadow", "stale"):
        if mode == "stale":
            start = start.replace("last.valid && key == last.key", "last.valid")
        return start + body[:-1] + f"""
    ++g6lc_calls;
    g6lc_hits += hit;
    const unsigned result = hit ? last.value : g6lc_eval(key);
    if (result != ({COUNT} | ({EMPTY} << 6)) || g6lc_eval(key) != result) std::_Exit(86);
    last = {{true, key, result}};
}}"""
    if mode == "memo":
        return start + f"""
    if (hit) {{ const unsigned result = last.value; {store} return; }}
""" + body[:-1] + f"    last = {{true, key, unsigned({COUNT} | ({EMPTY} << 6))}};\n}}"
    return start + """
    if (!hit) last = {true, key, g6lc_eval(key)};
    const unsigned result = last.value;
    """ + store + "\n}"


def split_fma(body):
    # Keep pipeline writes scheduled. All declarations before them are local temporaries.
    init, rest = body.split("    // Body\n", 1)
    offset = rest.index("    // VL_ROUTES ")
    pure = init + rest[offset:]
    if digest(pure.encode()) != FMA_AUDIT:
        raise ValueError("unreviewed FMA arithmetic boundary")
    return rest[:offset], pure


def prepare_fma(files, out, compact=False, resident=False):
    files[:] = [p for p in files if "VL_SHIFTR_WWI(100" in p.read_text()]
    sites = [split_fma(b) for p in files for b in BODY.findall(p.read_text())
             if "VL_SHIFTR_WWI(100" in b]
    if len(sites) != 32:
        raise ValueError("expected 32 FMA lanes")
    # All three words of the product/sum and all four aligned addend words are
    # observable by later scheduled functions. Never cache only the final sign.
    outputs = {
        "__PVT__exponent_addend": "SData", "__PVT__exponent_product": "SData",
        "__PVT__result_is_special": "CData", "__PVT__effective_subtraction": "CData",
        "__VdfgExtracted_h10bb1fce__1": "CData", "__PVT__addend_shamt_q": "CData",
        "__PVT__pre_round_sign": "CData", "__PVT__special_result": "IData",
        "__VdfgTmp_hd3f3c2bf__0": "IData", "__VdfgTmp_h4c468f83__0": "VlWide<3>",
        "__VdfgTmp_hbea1a60a__0": "VlWide<4>", "__VdfgTmp_h3fd1ef73__0": "VlWide<3>",
    }
    inputs = {
        "__PVT__inp_pipe_operands_q__BRA__95__03a0__KET__": "VlWide<3>",
        "__Vcellout__i_class_inputs__info_o": "IData", "__PVT__inp_pipe_op_q": "CData",
        "__PVT__inp_pipe_op_mod_q": "CData", "__PVT__inp_pipe_rnd_mode_q": "CData",
        "carry": "CData",
    }

    def fields(mapping):
        return "".join(f"    {t} {n};\n" for n, t in mapping.items())

    def equal(mapping, a, b):
        terms = []
        for n, t in mapping.items():
            suffixes = [f"[{i}]" for i in range(int(t[-2]))] if t.startswith("VlWide") else [""]
            terms.extend(f"{a}{n}{s} == {b}{n}{s}" for s in suffixes)
        return " && ".join(terms)

    (out / "fma.h").write_text('#pragma once\n#include "verilated.h"\n'
                               f"struct FmaKey {{\n{fields(inputs)}}};\n"
                               f"struct FmaResult {{\n{fields(outputs)}}};\n")
    pure = sites[0][1][:-1]
    for mapping, prefix in ((inputs, "key."), (outputs, "result.")):
        for name in mapping:
            pure = pure.replace("vlSelf->" + name, prefix + name)
    if "vlSelf" in pure or "vlSymsp" in pure:
        raise ValueError("incomplete FMA interface")
    if compact:
        # The reviewed shift chain places a 24-bit significand at bit 76;
        # its 7-bit right count is in [0,127], including all-zero windows.
        begin = pure.index("    VL_SHIFTL_WWI(100,")
        end = pure.index("    result.__VdfgTmp_hbea1a60a__0[0U]", begin)
        pure = pure[:begin] + """
    const __uint128_t aligned = (__uint128_t(__Vtemp_h44b3a08c__0[0U]) << 76)
                                >> result.__PVT__addend_shamt_q;
    for (unsigned i = 0; i < 4; ++i) __Vtemp_h60c2a629__0[i] = IData(aligned >> (32 * i));
""" + pure[end:]
    (out / "kernel.cpp").write_text("""#include "fma.h"
extern "C" void g6lc_kernel(const void* input, void* output) {
    const auto& key = *static_cast<const FmaKey*>(input);
    auto& result = *static_cast<FmaResult*>(output);
    // The generated 76-bit partial write preserves bit 76 of the 77-bit product.
    result.__VdfgTmp_h4c468f83__0[2U] = unsigned(key.carry) << 12;
""" + pure + "}\n")
    key = ", ".join("vlSelf->" + n for n in inputs if n != "carry")
    key += ", CData((vlSelf->__VdfgTmp_h4c468f83__0[2U] >> 12) & 1U)"
    restore = "".join(f"    vlSelf->{n} = result.{n};\n" for n in outputs)
    capture = "".join(f"    result.{n} = vlSelf->{n};\n" for n in outputs)
    compare = equal(outputs, "vlSelf->", "result.")

    def rewrite(match, mode):
        if "VL_SHIFTR_WWI(100" not in match.group():
            return match.group()
        scheduled, original = split_fma(match.group())
        start = scheduled + f"    const FmaKey key{{{key}}};\n"
        if mode in ("jit", "aot"):
            return start + "    FmaResult result;\n    g6lc_eval(&key, &result);\n" + restore + "}"
        if resident:
            # The producer has already invalidated changed operands. Only the
            # upper (next stage) control bits change in the scheduled prefix.
            if mode in ("shadow", "stale"):
                return start + f"""
    FmaResult result;
    g6lc_eval(&key, &result);
    ++g6lc_calls;
    g6lc_hits += slot.ready;
    if (slot.ready && !({compare})) std::_Exit(86);
""" + original[:-1] + f"""
    if (!({compare})) std::_Exit(87);
    slot.ready = true;
}}"""
            guard = scheduled + "    if (slot.ready) return;\n    slot.ready = true;\n"
            if mode == "memo":
                return guard + original
            return (guard + f"    const FmaKey key{{{key}}};\n    FmaResult result;\n"
                    + "    g6lc_eval(&key, &result);\n" + restore + "}")
        hit = "last.valid"
        saved = "key"
        key_type = "FmaKey"
        if compact:
            # The only use of rounding mode is equality with RDN. The upper
            # control bits belong to other pipeline stages, not this expression.
            start += """
    const auto& words = key.__PVT__inp_pipe_operands_q__BRA__95__03a0__KET__;
    const IData meta = (key.__Vcellout__i_class_inputs__info_o & 0xffffffU)
        | ((key.__PVT__inp_pipe_op_q & 15U) << 24)
        | ((key.__PVT__inp_pipe_op_mod_q & 1U) << 28)
        | (IData((key.__PVT__inp_pipe_rnd_mode_q & 7U) == 2U) << 29)
        | (IData(key.carry) << 30);
    const __uint128_t packed = words[0] | (__uint128_t(words[1]) << 32)
        | (__uint128_t(words[2]) << 64) | (__uint128_t(meta) << 96);
"""
            key_type, saved = "__uint128_t", "packed"
            if mode != "stale":
                hit += " && last.key == packed"
        elif mode != "stale":
            hit += " && " + equal(inputs, "key.", "last.key.")
        start += f"""
    static thread_local struct {{ {key_type} key; FmaResult value; bool valid; }} last{{}};
    const bool hit = {hit};
    auto& result = last.value;
"""
        if mode == "memo":
            return (start + "    if (hit) {\n" + restore + "    return; }\n" + original[:-1]
                    + capture + f"    last.key = {saved}; last.valid = true;\n}}")
        start += f"    if (!hit) {{ g6lc_eval(&key, &result); last.key = {saved}; last.valid = true; }}\n"
        if mode in ("shadow", "stale"):
            return start + original[:-1] + f"""
    ++g6lc_calls;
    g6lc_hits += hit;
    if (!({compare})) std::_Exit(86);
    FmaResult fresh;
    g6lc_eval(&key, &fresh);
    if (!({equal(outputs, 'fresh.', 'result.')})) std::_Exit(87);
}}"""
        return start + restore + "}"

    return rewrite


def compiler_slots(regions):
    """Bind the audited FMA boundary to direct compiler receiver edges, not lane suffixes."""
    by_name = {r["function"]: r for r in regions}
    if len(by_name) != len(regions):
        raise ValueError("ambiguous emitted function")
    slots, cold, receivers = {}, set(), set()
    shared = {"__PVT__inp_pipe_op_mod_q", "__PVT__inp_pipe_op_q", "__PVT__inp_pipe_valid_q"}
    required = shared | {"__PVT__inp_pipe_operands_q__BRA__95__03a0__KET__",
                         "__PVT__inp_pipe_rnd_mode_q", "__Vcellout__i_class_inputs__info_o"}
    expected = {"shared-store", "cold-invalidation", "complex-storage", "read-modify-write"}
    for r in sorted(regions, key=lambda row: row["receiver"]):
        if ["__VdfgTmp_h4c468f83__0", 2, 4096] not in r["feedback"] or len(r["stores"]) != 15:
            continue
        if len(r["producers"]) != 1:
            raise ValueError("missing or multiple arithmetic producers")
        producer, inputs = next(iter(r["producers"].items()))
        p = by_name.get(producer)
        if (not p or p["receiver"] != r["receiver"] or set(inputs) != required
                or r["receiver"] in receivers or len(p["stores"]) != 7
                or any(set(x["barriers"]) != expected or x["unresolved"]
                       or set(x["shared"]) != shared for x in (p, r))):
            raise ValueError("unreviewed producer or storage boundary")
        index = len(receivers)
        receivers.add(r["receiver"])
        slots[producer] = index, 0
        slots[r["function"]] = index, 1
        cold.update(p["invalidators"])
        cold.update(r["invalidators"])
    if len(slots) != 64 or len(cold) != 34:
        raise ValueError("incomplete compiler ownership graph")
    return slots, cold


def resident_units(model, files, out, rewrite, owners=None, combined=False, groups=False,
                   divider=False, max_sched=False):
    """Pinned single-thread NBA producer/consumer pairs; never infer ownership by name alone."""
    if digest((model.parent / "model.sha").read_bytes()) != OWNERSHIP_RECEIPT:
        raise ValueError("unreviewed scheduler receipt")
    fma_files = sorted(model.glob("*fma__pi15*__DepSet*.cpp"))
    files[:] = fma_files
    if owners is not None:
        if digest(owners.read_bytes()) != OWNERSHIP_DUMP:
            raise ValueError("unreviewed scheduler sidecar")
        with owners.open() as stream:
            regions = analyze(stream)["regions"]
        slots, invalidators = compiler_slots(regions)
    elif combined:
        raise ValueError("fp-resident requires --owners")
    with (out / "fma.h").open("a") as header:
        header.write("""
struct G6lcSlot { const void* owner; bool classified; bool ready; };
inline thread_local G6lcSlot g6lc_slots[32]{};
inline void g6lc_invalidate() {
    for (auto& slot : g6lc_slots) slot = {};
}
""")
    function = re.compile(r"^(?:VL_INLINE_OPT|VL_ATTR_COLD) void (\w+)\([^\n]+\) \{\n"
                          r".*?^}", re.M | re.S)
    lane = re.compile(r"g_lane__BRA__(\d+)__KET____DOT__g_comp__BRA__(\d+)__KET____DOT__i_fma__([01])$")
    marker = "    __PVT__i_class_inputs__DOT__gen_num_values__BRA__0__KET____DOT__value \n"

    def units(mode):
        seen = set()
        cold = 0

        def replace(match):
            nonlocal cold
            name, text = match[1], match[0]
            if owners is not None:
                invalidate = name in invalidators
            else:
                invalidate = any(tag in name for tag in ("___ctor_var_reset", "___eval_initial",
                                                         "___stl_sequent"))
            if invalidate:
                cold += 1
                return text.replace("{\n", "{\n    g6lc_invalidate();\n", 1)
            if owners is not None:
                if name not in slots:
                    return text
                index, stage = slots[name]
            else:
                site = lane.search(name)
                if not site or "___nba_sequent" not in name:
                    return text
                row, col, stage = map(int, site.groups())
                if row >= 8 or col >= 4:
                    raise ValueError("out of range FMA lane")
                index = 4 * row + col
            if (index, stage) in seen:
                raise ValueError("ambiguous FMA lane")
            seen.add((index, stage))
            enter = f"""
    auto& slot = g6lc_slots[{index}];
    if (slot.owner != vlSelf) slot = {{vlSelf, false, false}};
"""
            if stage == 1:
                if "VL_SHIFTR_WWI(100" not in text or len(BODY.findall(text)) != 1:
                    raise ValueError("unexpected FMA consumer")
                return BODY.sub(lambda m: enter + rewrite(m, mode), text)
            reset = re.search(r"^    if \((vlSymsp->TOP\.\w+__eng_rst_n)\) \{", text, re.M)
            if not reset or text.count(marker) != 1:
                raise ValueError("unexpected FMA producer")
            # Sample valid BEFORE the generated pipeline updates it. A hold
            # preserves the low control slices, classification and operands.
            changed = f"!{reset[1]} || (vlSelf->__PVT__inp_pipe_valid_q & 2U)"
            if mode == "stale":
                changed = "false"
            enter += f"    if ({changed}) slot.classified = slot.ready = false;\n"
            text = text[:reset.start()] + enter + text[reset.start():]
            if mode in ("shadow", "stale"):
                check = """
    const auto prior = vlSelf->__Vcellout__i_class_inputs__info_o;
"""
                return text.replace(marker, check + marker)[:-1] + """
    if (slot.classified && prior != vlSelf->__Vcellout__i_class_inputs__info_o)
        std::_Exit(86);
    slot.classified = true;
}"""
            return text.replace(marker, "    if (slot.classified) return;\n"
                                "    slot.classified = true;\n" + marker)

        result = {p: function.sub(replace, p.read_text()) for p in fma_files}
        if len(seen) != 64 or cold != 34:
            raise ValueError(f"incomplete ownership coverage: {len(seen)} sites, {cold} cold writers")
        return result

    if not combined:
        return units
    generate = extend(model, files, out, regions, units)
    if max_sched:
        from g6lc_max_groups import max_grouped
        return max_grouped(model, files, out, regions, slots, generate, owners)
    return grouped(model, files, out, regions, slots, generate, divider) if groups else generate


def build(model, out, family=None, owners=None):
    if family is None:
        family = "fp-max" if owners is not None else "lzc"
    receipt = {name: sha for sha, name in
               (line.split() for line in (model.parent / "model.sha").read_text().splitlines())}
    if digest((model / "replay").read_bytes()) != BASE:
        raise ValueError("requires reviewed level-2 non-PGO model")
    max_sched = family == "fp-max"
    divider = family == "fp-groups-dsq" or max_sched
    groups = family == "fp-groups" or divider
    combined = family == "fp-resident" or groups
    resident = family == "fma-resident" or combined
    if owners is not None and not resident:
        raise ValueError("--owners requires a resident family")
    fma = family in ("fma", "fma-compact") or resident
    compact = family == "fma-compact" or resident
    files = sorted(model.glob("*fma__pi15*__?.cpp" if fma else "*lzc__W33_M1*__?.cpp"))
    reviewed = [*files, *model.glob("*.h")]
    if resident:
        reviewed = [model / n for n in receipt if n.endswith((".cpp", ".h"))]
        if set(reviewed) != {*model.glob("*.cpp"), *model.glob("*.h")}:
            raise ValueError("unreviewed generated unit set")
    for p in reviewed:
        if digest(p.read_bytes()) != receipt[p.name]:
            raise ValueError(f"stale source {p}")
    out.mkdir()
    if fma:
        rewrite = prepare_fma(files, out, compact, resident)
        if resident:
            generate = resident_units(model, files, out, rewrite, owners, combined, groups,
                                      divider, max_sched)
        declaration = "void (*g6lc_eval)(const void*, void*)"
        signature = "void g6lc_kernel(const void*, void*)"
    else:
        bodies = [extract(b)[1] for p in files for b in BODY.findall(p.read_text())]
        if len(bodies) != 34:
            raise ValueError("expected 34 audited sites")
        rewrite = wrapper
        declaration = "unsigned (*g6lc_eval)(unsigned long long)"
        signature = "unsigned g6lc_kernel(unsigned long long)"
        kernel = bodies[0][:-1].replace(COUNT, "count").replace(EMPTY, "empty")
        (out / "kernel.cpp").write_text("""
using CData = unsigned char;
using IData = unsigned;
extern "C" unsigned g6lc_kernel(unsigned long long key) {
    unsigned in[] = {unsigned(key), unsigned(key >> 32)};
    CData count, empty;
""" + kernel + "    return count | (empty << 6);\n}\n")

    def llvm(*args):
        return subprocess.check_output(["llvm-config", *args], text=True).strip()

    def run(*args):
        subprocess.run(args, cwd=out, check=True)

    root = Path(os.environ["VERILATOR_ROOT"])
    run(Path(llvm("--bindir")) / "clang++", "-O3", "-march=native", "-std=c++17",
        "-I", root / "include", "-I", root / "include/vltstd", "-emit-llvm",
        "-c", "kernel.cpp", "-o", "full.bc" if compact else "kernel.bc")
    if compact:
        run(Path(llvm("--bindir")) / "llvm-extract", "--func=g6lc_kernel", "--recursive",
            "full.bc", "-o", "kernel.bc")
    bc = (out / "kernel.bc").read_bytes()
    (out / "kernel_bc.h").write_text("static const unsigned char kernel_bc[] = {"
                                     + ",".join(map(str, bc)) + "};\n")
    cxx = os.environ["CXX"]
    flags = ["-O3", "-march=native", "-std=gnu++17", "-fcoroutines", "-DVL_TIME_CONTEXT",
             "-I", model, "-I", root / "include", "-I", root / "include/vltstd"]
    common = [model / p for p in ("verilated.o", "verilated_dpi.o", "verilated_timing.o",
                                  "verilated_threads.o", "Vtb_g6lc_apu_vgsys__ALL.a")]
    run(Path(llvm("--bindir")) / "clang++", "-O3", "-march=native", "-c",
        "kernel.bc", "-o", "kernel.o")
    (out / "aot.cpp").write_text(f'extern "C" {signature};\nauto g6lc_eval = &g6lc_kernel;\n')
    run(cxx, "-c", "aot.cpp", "-o", "aot.o")
    run(cxx, "-Wl,--build-id", *common, "-pthread", "-lpthread", "-latomic", "-o", "relinked")
    if digest((out / "relinked").read_bytes()) != BASE:
        raise ValueError("retained native archive no longer reconstructs the baseline")
    modes = ("shadow", "stale", "memo", "jitmemo") if resident else (
        "shadow", "stale", "memo", "jit", "jitmemo", "aot", "aotmemo")
    for mode in modes:
        objects = []
        if resident:
            units = generate(mode)
        def compile_unit(p):
            text = units[p] if resident else BODY.sub(lambda m: rewrite(m, mode), p.read_text())
            unit = out / f"{mode}-{p.name}"
            unit.write_text(('#include "fma.h"\n' if fma else '') +
                            "#include <cstdlib>\n#include <cstdint>\n"
                            f"extern {declaration};\n"
                            "extern uint64_t g6lc_calls, g6lc_hits;\n" + text)
            obj = f"{mode}-{p.stem}.o"
            counters = combined and (mode == "shadow" or (groups and mode == "stale"))
            run(cxx, *flags, *(["-DG6LC_FP_SHADOW"] if counters else []),
                "-c", unit, "-o", obj)
            return obj

        with ThreadPoolExecutor(max_workers=4 if groups else 1) as pool:
            objects.extend(pool.map(compile_unit, files))
        libs = []
        if mode.startswith("aot"):
            objects.extend(["kernel.o", "aot.o"])
        elif mode != "memo":
            obj = f"{mode}-engine.o"
            run(cxx, "-O3", *llvm("--cxxflags").split(), "-I.", "-c",
                *(["-DG6LC_FMA"] if fma else []),
                *(["-DG6LC_SHADOW"] if mode in ("shadow", "stale") else []),
                Path(__file__).resolve().with_suffix(".cpp"), "-o", obj)
            objects.append(obj)
            libs = llvm("--ldflags", "--libs", "orcjit", "native", "bitreader").split()
        run(cxx, "-Wl,--build-id", *objects, *common, "-pthread", "-latomic", *libs, "-o", mode)
        print(mode, digest((out / mode).read_bytes()), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("model", type=Path)
    parser.add_argument("out", type=Path)
    parser.add_argument("--family", choices=["lzc", "fma", "fma-compact", "fma-resident",
                                             "fp-resident", "fp-groups", "fp-groups-dsq", "fp-max"],
                        help="default: fp-max with --owners, otherwise lzc")
    parser.add_argument("--owners", type=Path, help="reviewed --dumpi-sentinelowners 1 sidecar")
    args = parser.parse_args()
    build(args.model.resolve(), args.out.resolve(), args.family, args.owners)
