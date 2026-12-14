#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Group scheduled calls in the pinned single-thread VGSYS NBA trigger."""
from dataclasses import dataclass
import re

from g6lc_fp_regions import DEST, FUNCTION, plan


CALL = re.compile(r"        (\w+)\(\(&vlSymsp->(\w+)\)\);")
VALID = "__PVT__inp_pipe_valid_q"
RESET = "vlSymsp->TOP.tb_g6lc_apu_vgsys__DOT__i_dut__DOT__gen_on__DOT__eng_rst_n"
PIPE = re.compile(r"    vlSelf->(__PVT__inp_pipe_\w+_q) = [^;]+;\n")
WIDTH = {"fma": 32, "cast": 8, "nc": 8}
DOWNSTREAM = {"lzc": ("__PVT__cnt_o", "__PVT__empty_o"),
              "round": ("__PVT__round_sticky_bits", "__PVT__pre_round_abs", "__PVT__rounded_abs")}


@dataclass(frozen=True)
class Site:
    line: int
    call: str
    receiver: str
    body: str
    lane: int

    @property
    def obj(self):
        return "vlSymsp->" + self.receiver


def collect(lines, definitions, regions, fma_slots):
    slots, _ = plan(regions)
    slots.update({name: ("fma", *slot) for name, slot in fma_slots.items()})
    receivers = {r["function"]: r["receiver"] for r in regions}
    parents = {receivers[name].removeprefix("(&vlSymsp->").removesuffix(")"): lane
               for name, (lane, stage) in fma_slots.items()
               if stage == 0}
    groups = {}
    for i, line in enumerate(lines):
        match = CALL.fullmatch(line)
        if not match:
            continue
        name, obj = match.groups()
        if name in slots:
            family, lane, stage = slots[name]
            if receivers[name] != f"(&vlSymsp->{obj})":
                raise ValueError("different scheduled receiver")
            key = family, "consume" if stage else "produce"
        elif obj.endswith("__i_lzc") and obj[:-7] in parents:
            lane, key = parents[obj[:-7]], ("fma", "lzc")
            if set(re.findall(r"vlSymsp->(\w+)\.", definitions[name])) != {obj[:-7]}:
                raise ValueError("unrelated leading-zero input")
        elif obj in parents and "___nba_sequent" in name:
            lane, key = parents[obj], ("fma", "round")
        else:
            continue
        body = definitions[name].split("    // Body\n", 1)[1]
        if key[1] in DOWNSTREAM:
            if (set(DEST.findall(body)) != set(DOWNSTREAM[key[1]])
                    or re.search(r"VL_(?:STOP|WRITE|FATAL|RAND|FINISH)", body)):
                raise ValueError("unreviewed downstream writer")
        groups.setdefault(key, []).append(Site(i, line, obj, body, lane))
    expected = [(f, s) for s in ("produce", "consume") for f in ("nc", "cast", "fma")]
    expected.extend([("fma", "lzc"), ("fma", "round")])
    if list(groups) != expected:
        raise ValueError(f"unexpected schedule {list(groups)}")
    first = lines.index("    if (vlSelf->__VnbaTriggered.at(3U)) {")
    last = lines.index("    }", first)
    for (family, stage), sites in groups.items():
        if (sorted(s.lane for s in sites) != list(range(WIDTH[family]))
                or not first < sites[0].line <= sites[-1].line < last
                or sites[-1].line - sites[0].line + 1 != len(sites)):
            raise ValueError(f"split or incomplete group {family} {stage}")
    return groups


def hold(site, family, stage):
    if stage == "produce":
        # On this closure the other low-slice writes are identities on holds.
        if (not site.body.startswith(f"    if ({RESET}) {{")
                or f"if ((2U & (IData)(vlSelf->{VALID})))" not in site.body):
            raise ValueError("unknown producer hold predicate")
        return f"{site.obj}.{VALID} &= ~1U;"
    if stage == "consume":
        # Keep the original assignments to the input halves at this call site.
        n = 3 if family == "fma" else 4
        prefix = "".join(m[0] for m in list(PIPE.finditer(site.body))[:n])
        if not site.body.startswith(prefix) or prefix.count(";") != n or VALID not in prefix:
            raise ValueError("unknown input pipeline prefix")
        return " ".join(prefix.replace("vlSelf->", site.obj + ".").split())
    return ""


def emit_group(family, stage, sites, shadow):
    mask = "g6lc_mask_" + family
    code = []
    if stage == "produce":
        # The masks are local to one invocation of the trigger, never carried
        # through another NBA epoch. Cold writers clear the family's slots.
        array = "g6lc_slots" if family == "fma" else "g6lc_" + family
        anchor = next(s for s in sites if s.lane == 0)
        force = f"!{RESET} || {array}[0].owner != &{anchor.obj} || !{array}[0].ready"
        if family == "fma":
            force += " || !g6lc_round_valid"
        bits = " | ".join(f"((({s.obj}.{VALID} >> 1U) & 1U) << {s.lane}U)" for s in sites)
        code.append(f"const unsigned {mask} = ({force}) ? 0x{(1 << len(sites))-1:x}U : ({bits});")
    if shadow:
        idx = ("fma", "cast", "nc").index(family)
        if stage == "produce":
            code.append(f"g6lc_group_stats.observe({idx}, {mask}, {len(sites)});")
        for s in sites:
            fields = DOWNSTREAM.get(stage, ())
            if stage == "produce":
                fields = sorted(set(re.findall(r"vlSelf->(__PVT__inp_pipe_\w+)", s.body)))
            code.append("{")
            for i, field in enumerate(fields):
                code.append(f"auto old{i} = {s.obj}.{field};")
                if field == VALID:
                    code.append(f"old{i} &= ~1U;")
            code.append(s.call)
            for i, field in enumerate(fields):
                code.append(f"if (!({mask} & (1U << {s.lane})) && "
                            f"std::memcmp(&old{i}, &{s.obj}.{field}, sizeof old{i})) std::_Exit(94);")
            code.append("}")
    else:
        # Avoid the lane-by-lane dispatch ladder on the common all-idle path.
        code.append(f"if ({mask}) {{")
        for s in sites:
            fallback = hold(s, family, stage)
            code.append(f"if ({mask} & (1U << {s.lane})) {{ {s.call} }}")
            if fallback:
                code.append(f"else {{ {fallback} }}")
        if stage not in DOWNSTREAM:
            code.append("} else {")
            code.extend(hold(s, family, stage) for s in sites)
        code.append("}")
    if stage == "round":
        code.append("g6lc_round_valid = true;")
    return "\n".join(code)


def divider_pairs(model, lines):
    """Only the two adjacent, receiver-local NBA comb bodies, never iteration updates."""
    header, = model.glob("*divsqrt_th_32__pi13.h")
    declarations = header.read_text()
    fields = re.findall(r"([QISC]Data)/\*\d+:0\*/ (\w+);", declarations)
    if "VL_OUT8(in_ready_o,0,0);" not in declarations:
        raise ValueError("unknown divider port")
    fields.append(("CData", "in_ready_o"))
    sources = "\n".join(p.read_text() for p in sorted(model.glob("*divsqrt_th_32__pi13*__?.cpp")))
    methods = {m[1]: m[0].split("    // Body\n", 1)[1] for m in FUNCTION.finditer(sources)
               if "___nba_comb" in m[1]}
    calls = [(i, match[1], match[2]) for i, line in enumerate(lines)
             if (match := CALL.fullmatch(line)) and match[1] in methods]
    if (len(methods) != 18 or {name for _, name, _ in calls} != set(methods)
            or len(calls) != 18 or calls[-1][0] - calls[0][0] != 17
            or lines[calls[0][0] - 1].strip() != "if (vlSelf->__VnbaTriggered.wordAny(0U, 0xaULL)) {"):
        raise ValueError("unreviewed divider schedule")
    pairs, shapes = [], set()
    for a, b in zip(calls[::2], calls[1::2]):
        if a[2] != b[2] or not a[1].endswith("__0") or not b[1].endswith("__1"):
            raise ValueError("unpaired divider receiver")
        body = re.sub(r"//[^\n]*", "", methods[a[1]] + methods[b[1]])
        shapes.add(re.sub(r"\s+|__Vtableidx\d+", "", body))
        if (re.search(r"vlSymsp|\bVL_|\b(?:return|goto|throw|static|volatile)\b", body)
                or set(re.findall(r"\b(\w+)\s*\(", body)) - {"if"}
                or len(set(DEST.findall(body))) != 45):
            raise ValueError("unexpected divider effects")
        pairs.append((a[2], lines[a[0]], lines[b[0]]))
    if len(shapes) != 1 or len({p[0] for p in pairs}) != 9:
        raise ValueError("inconsistent divider kernels")
    members = set(re.findall(r"vlSelf->(\w+)", body))
    fields = [(t, n) for t, n in fields if n in members]
    if len(members) != 95 or {n for _, n in fields} != members:
        raise ValueError("non-scalar divider dependency")
    return calls[0][0], pairs, fields


def divider_code(pairs, fields, shadow):
    # Explicit arrays exclude all padding, pointers, clocks and simulator bookkeeping.
    # Include every output as well as inputs: a prior call must itself have been
    # a fixed point before its receiver can be skipped.
    members, init, comparisons = [], [], []
    for dtype in ("QData", "IData", "SData", "CData"):
        names = [n for t, n in fields if t == dtype]
        key = dtype[0]
        members.append(f"{dtype} {key}[{len(names)}];")
        init.append("{" + ", ".join("lane." + n for n in names) + "}")
        comparisons.append(f"!std::memcmp({key}, rhs.{key}, sizeof {key})")
    code = [f"""
    struct Key {{
        {' '.join(members)}
        bool same(const Key& rhs) const {{ return {' && '.join(comparisons)}; }}
    }};
    const auto capture = [](const auto& lane) {{
        return Key{{{', '.join(init)}}};
    }};
    struct Entry {{ const void* owner; bool stable; Key previous; }};
    static thread_local Entry cache[9]{{}};
    unsigned dsq_mask = 0;
"""]
    for i, (obj, _, _) in enumerate(pairs):
        code.append(f"""
    {{
        auto& entry = cache[{i}];
        const auto& lane = vlSymsp->{obj};
        const Key before = capture(lane);
        if (!entry.stable || entry.owner != &lane || !entry.previous.same(before)) {{
            dsq_mask |= 1U << {i};
            entry = {{&lane, false, before}};
        }}
    }}""")
    if shadow:
        code.append("g6lc_group_stats.observe(3, dsq_mask, 9);")
    else:
        code.append("if (dsq_mask) {")
    for i, (obj, first, second) in enumerate(pairs):
        flag = f"(dsq_mask & (1U << {i}))"
        code.append("{" if shadow else f"if {flag} {{")
        code.extend([first, second, f"""
        auto& entry = cache[{i}];
        entry.stable = entry.previous.same(capture(vlSymsp->{obj}));"""])
        if shadow:
            code.append(f"if (!{flag} && !entry.stable) std::_Exit(95);")
        code.append("}")
    if not shadow:
        code.append("}")
    return "\n".join(code)


def grouped(model, files, out, regions, slots, generate, divider=False):
    root, = model.glob("*root__DepSet*__14.cpp")
    ctor, = model.glob("*lzc__W33_M1*__DepSet*__Slow.cpp")
    definitions = {m[1]: m[0] for p in [*files, *model.glob("*lzc__W33_M1*__?.cpp")]
                   for m in FUNCTION.finditer(p.read_text())}
    lines = root.read_text().splitlines()
    groups = collect(lines, definitions, regions, slots)
    if divider:
        start, pairs, fields = divider_pairs(model, lines)
        if start <= groups["fma", "round"][-1].line:
            raise ValueError("divider overlaps FP schedule")
    files.extend([root, ctor])
    with (out / "fma.h").open("a") as header:
        header.write("""
inline thread_local bool g6lc_round_valid = false;
#ifdef G6LC_FP_SHADOW
struct G6lcGroupStats {
    unsigned long long calls[4]{}, idle[4]{}, active[4]{}, mixed[4]{};
    void observe(unsigned i, unsigned mask, unsigned n) {
        ++calls[i];
        idle[i] += !mask;
        const unsigned count = __builtin_popcount(mask);
        active[i] += count;
        mixed[i] += count && count < n;
    }
    ~G6lcGroupStats() {
        for (int i = 0; i < 4; ++i) if (calls[i])
            std::fprintf(stderr, "GROUP %d calls=%llu idle=%llu active=%llu mixed=%llu\\n",
                         i, calls[i], idle[i], active[i], mixed[i]);
    }
};
inline G6lcGroupStats g6lc_group_stats;
#endif
""")

    def units(mode):
        result = generate(mode)
        source = lines.copy()
        if divider:
            source[start:start + 18] = [divider_code(pairs, fields, mode in ("shadow", "stale"))]
        for (family, stage), sites in reversed(list(groups.items())):
            # Noncomp min/max contains a runtime assertion; always call it.
            if family == "nc" and stage == "consume":
                continue
            body = emit_group(family, stage, sites, mode in ("shadow", "stale"))
            source[sites[0].line:sites[-1].line + 1] = [body]
        result[root] = '#include <cstring>\n' + "\n".join(source) + "\n"
        text = ctor.read_text()
        if text.count("    vlSelf->__PVT__cnt_o = 0;") != 1:
            raise ValueError("unexpected LZC constructor")
        result[ctor] = text.replace("    vlSelf->__PVT__cnt_o = 0;",
                                    "    g6lc_round_valid = false;\n    vlSelf->__PVT__cnt_o = 0;")
        return result

    return units
