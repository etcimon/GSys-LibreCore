#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Extra native resident regions for the receipt-checked single-thread ORC experiment."""
import re


FUNCTION = re.compile(r"^(?:VL_INLINE_OPT|VL_ATTR_COLD) void (\w+)\([^\n]+\) \{\n.*?^}",
                      re.M | re.S)
DEST = re.compile(r"vlSelf->(\w+(?:\[\d+U\])?)\s*=(?!=)")
SHARED = {"__PVT__inp_pipe_" + name + "_q" for name in ("valid", "op", "op_mod", "rnd_mode")}


def plan(regions):
    slots, cold = {}, set()
    for family, marker, counts, n_cold in (
            ("cast", "__PVT__int_result", (16, 24), 11),
            ("nc", "__PVT__result_d", (11, 6), 10)):
        consumers = [r for r in regions if marker in r["stores"] and set(r["shared"]) == SHARED]
        by_name = {r["function"]: r for r in regions}
        writers = set()
        for n, c in enumerate(sorted(consumers, key=lambda r: r["receiver"])):
            if len(c["producers"]) != 1:
                raise ValueError("ambiguous producer")
            p = by_name[next(iter(c["producers"]))]
            if p["receiver"] != c["receiver"] or set(p["producers"]) != {c["function"]}:
                raise ValueError("unpaired receiver")
            for stage, r in enumerate((p, c)):
                if (len(r["stores"]) != counts[stage] or r["unresolved"]
                        or set(r["shared"]) != SHARED or r["function"] in slots):
                    raise ValueError("unreviewed FP writer")
                slots[r["function"]] = family, n, stage
                writers.update(r["invalidators"])
        if len(consumers) != 8 or len(writers) != n_cold:
            raise ValueError(f"unexpected {family} coverage: {len(consumers)}, {len(writers)}")
        cold.update(writers)
    return slots, cold


def guard(text, family, index, stage, shadow):
    start, body = text.split("    // Body\n", 1)
    start += f"""    // Body
    auto& state = g6lc_{family}[{index}];
    if (state.owner != vlSelf) state = {{vlSelf, false, false}};
"""
    if not stage:
        reset = re.match(r"    if \((vlSymsp->TOP\.\w+__eng_rst_n)\) \{", body)
        if not reset or "if ((2U & (IData)(vlSelf->__PVT__inp_pipe_valid_q)))" not in body:
            raise ValueError("unexpected transfer guard")
        start += f"""    if (!{reset[1]} || (vlSelf->__PVT__inp_pipe_valid_q & 2U))
        state.classified = state.ready = false;
"""
    markers = {"cast": (r"__Vfunc_exp_bits__\d+__fmt", "vlSelf->__PVT__fp_result_is_special"),
               "nc": ("vlSelf->__PVT__operand_a_smaller", "__PVT__cmp_result")}
    match = re.search(r"^    " + markers[family][stage] + " = ", body, re.M)
    if not match:
        raise ValueError("missing computational boundary")
    prefix, tail = body[:match.start()], body[match.start():-1]
    if stage and family == "nc" and "VL_STOP_MT(" not in prefix:
        raise ValueError("min/max assertion must precede the guard")
    outputs = sorted(set(DEST.findall(tail)))
    if (len(outputs) != {"cast": (8, 20), "nc": (5, 1)}[family][stage]
            or "vlSymsp" in tail or "__PVT__inp_pipe_" in " ".join(outputs)
            or re.search(r"VL_(?:STOP|WRITE|FATAL|RAND|FINISH)", tail)):
        raise ValueError("unreviewed side effect or output set")
    valid = "state.ready" if stage else "state.classified"
    if not shadow:
        return start + prefix + f"    if ({valid}) return;\n    {valid} = true;\n" + tail + "}"
    before = "".join(f"    const auto prior{i} = vlSelf->{field};\n"
                     for i, field in enumerate(outputs))
    diff = " || ".join(f"prior{i} != vlSelf->{field}" for i, field in enumerate(outputs))
    counter = (0 if family == "cast" else 2) + stage
    return start + prefix + before + tail + f"""
    ++g6lc_fp_stats.calls[{counter}];
    if ({valid}) {{
        ++g6lc_fp_stats.hits[{counter}];
        if ({diff}) std::_Exit(90 + {counter});
    }}
    {valid} = true;
}}"""


def extend(model, files, out, regions, generate):
    slots, cold = plan(regions)
    extra = sorted(p for p in model.glob("*__DepSet*.cpp")
                   if "fpnew_cast_multi__pi16" in p.name or "fpnew_noncomp__pi17" in p.name)
    files.extend(extra)
    with (out / "fma.h").open("a") as header:
        header.write("""
inline thread_local G6lcSlot g6lc_cast[8]{}, g6lc_nc[8]{};
inline void g6lc_fp_invalidate() {
    for (auto& entry : g6lc_cast) entry = {};
    for (auto& entry : g6lc_nc) entry = {};
}
#ifdef G6LC_FP_SHADOW
struct G6lcFpStats {
    unsigned long long calls[4]{}, hits[4]{};
    ~G6lcFpStats() {
        for (int i = 0; i < 4; ++i)
            std::fprintf(stderr, "FP stage=%d calls=%llu hits=%llu\\n", i, calls[i], hits[i]);
    }
};
inline G6lcFpStats g6lc_fp_stats;
#endif
""")

    def units(mode):
        seen = set()

        def replace(match):
            name, text = match[1], match[0]
            if name in seen or name not in cold | slots.keys():
                raise ValueError(f"unexpected generated function {name}")
            seen.add(name)
            if name in cold:
                return text.replace("{\n", "{\n    g6lc_fp_invalidate();\n", 1)
            return guard(text, *slots[name], mode == "shadow")

        result = generate(mode)
        for p in extra:
            result[p] = FUNCTION.sub(replace, p.read_text())
        if seen != cold | slots.keys():
            raise ValueError("missing FP writer")
        return result

    return units
