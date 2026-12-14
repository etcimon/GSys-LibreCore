#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Producer-epoch divider, two-step versioned SRAM and raster FMA NBA scheduling."""
from collections import defaultdict
from dataclasses import dataclass
import re

from g6lc_fp_regions import DEST, FUNCTION, plan
from g6lc_scheduled_groups import CALL, collect, emit_group


PORT = re.compile(r"VL_(?:IN|OUT)W?(8|16|32|64)?\((\w+),")
SCALAR = re.compile(r"([QISC]Data)/\*\d+:0\*/ (\w+);")
WIDTH_TYPE = {"8": "CData", "16": "SData", "32": "IData", "64": "QData"}
METHOD = re.compile(r"^(?:(?:VL_INLINE_OPT|VL_ATTR_COLD)\s+)?void (\w+)\([^\n]+\) \{\n.*?^}",
                    re.M | re.S)


@dataclass(frozen=True)
class SramSite:
    line: int
    call: str
    receiver: str
    rst: str
    req: str
    outputs: tuple


def verify_family_ownership(owners_path):
    """Prove from the compiler sidecar that no external NBA/comb writer touches these families."""
    lines = owners_path.read_text().splitlines()
    if not lines or lines[0] != "sentinel-owners-1":
        raise ValueError("invalid ownership sidecar")
    funcs = {}
    self_writes = defaultdict(set)
    ext_writes = defaultdict(set)
    current = None
    for line in lines[1:]:
        parts = line.split("\t")
        if parts[0] == "F":
            _, fid, name, slow, loose = parts
            current = name
            funcs[name] = (slow == "1", loose == "1")
        elif parts[0] == "V":
            var, _, recv, acc = parts[1], parts[2], parts[3], parts[4]
            if acc != "R":
                if recv == "this":
                    self_writes[current].add(var)
                else:
                    ext_writes[var].add((current, recv))
    cold = {}
    expected = {
        "fpnew_divsqrt_th_32__pi13": (48, 21),
        "fpnew_fma__pi12": (3, 2),
        "tc_sram__": (74, 9),
    }
    for family, (n_hot, n_cold) in expected.items():
        matched = [name for name in funcs if family in name]
        inv = {name for name in matched
               if funcs[name][0] or "___eval_initial" in name or "___stl_sequent" in name}
        hot = set(matched) - inv
        if len(hot) != n_hot or len(inv) != n_cold:
            raise ValueError(f"unexpected {family} ownership counts: {len(hot)}, {len(inv)}")
        written_vars = {var for name in matched for var in self_writes[name]}
        foreign = {w for var in written_vars for w in ext_writes[var]
                   if w[0] not in inv or "___ctor_var_reset" not in w[0]}
        if foreign:
            raise ValueError(f"external writer on {family}: {foreign}")
        cold[family] = inv
    return cold


def verify_no_direct_member_writes(model, receivers):
    """Cross-check emitted C++ for direct or macro writes to protected submodule members."""
    names = set(receivers)
    pattern = re.compile(r"[^\n;{}]*vlSymsp->(\w+)\.(\w+)[^\n;{}]*")
    for path in sorted(model.glob("*.cpp")):
        text = path.read_text()
        for match in pattern.finditer(text):
            stmt = match[0]
            obj, field = match.groups()
            if obj not in names:
                continue
            if re.search(rf"vlSymsp->{obj}\.{field}\b\s*=(?!=)", stmt) or "VL_ASSIGN" in stmt:
                raise ValueError(f"direct external write to {obj}.{field} in {path.name}")


def snap_struct(struct_name, fn_name, typed_fields):
    members, init, checks = [], [], []
    for dtype in ("QData", "IData", "SData", "CData"):
        names = [n for t, n in typed_fields if t == dtype]
        if not names:
            continue
        key = dtype[0]
        members.append(f"{dtype} {key}[{len(names)}];")
        init.append("{" + ", ".join("lane." + n for n in names) + "}")
        checks.append(f"!std::memcmp({key}, rhs.{key}, sizeof {key})")
    return f"""
struct {struct_name} {{
    {' '.join(members)}
    bool same(const {struct_name}& rhs) const {{ return {' && '.join(checks)}; }}
}};
template <typename T>
inline {struct_name} {fn_name}(const T& lane) {{
    return {struct_name}{{{', '.join(init)}}};
}}
"""


def divsqrt_plan(model, lines, cold_set):
    header, = model.glob("*divsqrt_th_32__pi13.h")
    htext = header.read_text()
    field_types = {name: dtype for dtype, name in SCALAR.findall(htext)}
    for width, name in PORT.findall(htext):
        if width in WIDTH_TYPE:
            field_types[name] = WIDTH_TYPE[width]
    if len(field_types) < 140:
        raise ValueError("incomplete divider header parse")

    cpp_files = sorted(model.glob("*divsqrt_th_32__pi13*__DepSet*.cpp"))
    methods = {}
    for path in cpp_files:
        for m in METHOD.finditer(path.read_text()):
            methods[m[1]] = m[0]
    if {k for k in methods if k in cold_set} != cold_set:
        raise ValueError("missing divider cold functions")

    hot = {k: v.split("    // Body\n", 1)[1] for k, v in methods.items() if k not in cold_set}
    calls = [(i, m[1], m[2]) for i, line in enumerate(lines)
             if (m := CALL.fullmatch(line)) and m[1] in hot]
    # Expect 5 contiguous blocks in ___eval_nba: 18 seq01, 9 seq2, 9 seq3, 9 seq4, 18 comb.
    blocks = []
    for item in calls:
        if blocks and blocks[-1][-1][0] == item[0] - 1:
            blocks[-1].append(item)
        else:
            blocks.append([item])
    if [len(b) for b in blocks] != [18, 9, 9, 9, 18]:
        raise ValueError(f"unexpected divider schedule blocks {[len(b) for b in blocks]}")
    b_seq01, b_seq2, b_seq3, b_seq4, b_comb = blocks
    order = [b_seq2[i][2] for i in range(9)]
    if (len(set(order)) != 9
            or [b_seq01[2 * i][2] for i in range(9)] != order
            or [b_seq01[2 * i + 1][2] for i in range(9)] != order
            or [b_seq3[i][2] for i in range(9)] != order
            or [b_seq4[i][2] for i in range(9)] != order
            or [b_comb[2 * i][2] for i in range(9)] != order
            or [b_comb[2 * i + 1][2] for i in range(9)] != order):
        raise ValueError("inconsistent divider receiver ordering")

    seq_writes, comb_writes = set(), set()
    for i in range(9):
        s0, s1 = hot[b_seq01[2 * i][1]], hot[b_seq01[2 * i + 1][1]]
        c0, c1 = hot[b_comb[2 * i][1]], hot[b_comb[2 * i + 1][1]]
        s4 = hot[b_seq4[i][1]]
        for body in (s0, s1, s4, c0, c1):
            clean = re.sub(r"//[^\n]*", "", body)
            if re.search(r"vlSymsp|\bVL_(?!DBG|DEBUG)", clean):
                raise ValueError("unexpected external or macro effect in pure divider stage")
        seq_writes.update(re.findall(r"vlSelf->(\w+)\s*=(?!=)", s0 + s1))
        comb_writes.update(re.findall(r"vlSelf->(\w+)\s*=(?!=)", c0 + c1))
        if set(re.findall(r"vlSelf->(\w+)\s*=(?!=)", s4)) != {"__PVT__held_result_q"}:
            raise ValueError("unexpected divider __4 body")
    seq_writes.discard("__Vdly__held_result_q")
    for name in seq_writes | comb_writes:
        if name not in field_types:
            raise ValueError(f"untyped divider field {name}")

    # Audit every dsq__2 and dsq__3 body.
    d2_info = {}
    d2_pre_fields = None
    d3_fields = []
    for i in range(9):
        fn2 = b_seq2[i][1]
        clean2 = re.sub(r"//[^\n]*", "", hot[fn2])
        split_at = clean2.index("    vlSelf->__PVT__i_divsqrt_thead__DOT__ex1_op0_id")
        a_start = clean2.index("    if ((1U & (~ VL_ONEHOT0_I(")
        a_end = clean2.index("\n    }\n", a_start) + 7
        pre, mid, assert_blk, post = (clean2[:split_at], clean2[split_at:a_start],
                                      clean2[a_start:a_end], clean2[a_end:-1])
        if re.findall(r"vlSelf->(\w+)\s*=(?!=)", assert_blk) or "VL_STOP_MT(" not in assert_blk:
            raise ValueError("unexpected divider assertion block")
        pre_w = sorted(set(re.findall(r"vlSelf->(\w+)\s*=(?!=)", pre)))
        if d2_pre_fields is None:
            d2_pre_fields = pre_w
        elif d2_pre_fields != pre_w:
            raise ValueError("inconsistent divider __2 sequential register set")
        tail = mid + post
        live_in, seen_w = set(), set()
        for stmt in tail.split(";"):
            if not stmt.strip():
                continue
            lhs = re.findall(r"vlSelf->(\w+)\s*=(?!=)", stmt)
            rhs = stmt.split("=", 1)[1] if lhs else stmt
            for var in re.findall(r"vlSelf->(\w+)", rhs):
                if var not in seen_w:
                    live_in.add(var)
            seen_w.update(lhs)
        if not live_in <= set(pre_w) or "vlSymsp" in tail:
            raise ValueError("divider __2 tail reads unguarded state")
        tail_w = sorted(seen_w - set(pre_w))
        d2_info[fn2] = (i, pre, assert_blk, mid + post, tail_w)

        fn3 = b_seq3[i][1]
        w3 = sorted(set(re.findall(r"vlSelf->(\w+)\s*=(?!=)", hot[fn3])))
        if not 1 <= len(w3) <= 4 or any(w not in field_types for w in w3):
            raise ValueError("unexpected divider __3 writes")
        d3_fields.append(w3)

    return dict(
        files=cpp_files,
        receivers=order,
        blocks=(b_seq01, b_seq2, b_seq3, b_seq4, b_comb),
        seq_fields=[(field_types[n], n) for n in sorted(seq_writes)],
        comb_fields=[(field_types[n], n) for n in sorted(comb_writes)],
        pre_fields=[(field_types[n], n) for n in d2_pre_fields],
        d2_info=d2_info,
        d3_fields=[( [(field_types[n], n) for n in w3] ) for w3 in d3_fields],
        field_types=field_types,
    )


def rewrite_divsqrt_units(plan_data, cold_set, shadow):
    d2_info = plan_data["d2_info"]
    ftypes = plan_data["field_types"]
    tail_helpers = []
    for fn2, (idx, _, _, _, tail_w) in sorted(d2_info.items(), key=lambda x: x[1][0]):
        tail_helpers.append(snap_struct(f"G6lcDsqTail{idx}", f"g6lc_capture_dsq_tail{idx}",
                                        [(ftypes[n], n) for n in tail_w]))

    def transform_fn(match):
        name, text = match[1], match[0]
        if name in cold_set:
            return text.replace("{\n", "{\n    g6lc_dsq_invalidate();\n", 1)
        if name not in d2_info:
            return text
        idx, pre, assert_blk, tail, _ = d2_info[name]
        head = text.split("    // Body\n", 1)[0] + "    // Body\n"
        if shadow:
            return (head
                    + f"    auto& g6lc_slot = g6lc_dsq_slots[{idx}];\n"
                    + "    const bool g6lc_same = (g6lc_slot.owner == vlSelf);\n"
                    + "    const auto g6lc_pre0 = g6lc_capture_dsq_pre(*vlSelf);\n"
                    + f"    const auto g6lc_tail0 = g6lc_capture_dsq_tail{idx}(*vlSelf);\n"
                    + pre + assert_blk
                    + "    const auto g6lc_pre1 = g6lc_capture_dsq_pre(*vlSelf);\n"
                    + "    const bool g6lc_skip = g6lc_same && g6lc_slot.d2_settled && g6lc_pre0.same(g6lc_pre1);\n"
                    + tail
                    + f"    const bool g6lc_tail_same = g6lc_tail0.same(g6lc_capture_dsq_tail{idx}(*vlSelf));\n"
                    + "    if (g6lc_skip && !g6lc_tail_same) std::_Exit(95);\n"
                    + "    if (!g6lc_same || !g6lc_pre0.same(g6lc_pre1) || !g6lc_tail_same) {\n"
                    + "        g6lc_slot.seq_settled = false;\n"
                    + "        g6lc_slot.comb_settled = false;\n"
                    + "    }\n"
                    + "    g6lc_slot.owner = vlSelf;\n"
                    + "    g6lc_slot.d2_settled = true;\n}")
        return (head
                + f"    auto& g6lc_slot = g6lc_dsq_slots[{idx}];\n"
                + "    const bool g6lc_same = (g6lc_slot.owner == vlSelf);\n"
                + "    const auto g6lc_pre0 = g6lc_capture_dsq_pre(*vlSelf);\n"
                + pre + assert_blk
                + "    const auto g6lc_pre1 = g6lc_capture_dsq_pre(*vlSelf);\n"
                + "    if (g6lc_same && g6lc_slot.d2_settled && g6lc_pre0.same(g6lc_pre1)) return;\n"
                + f"    const auto g6lc_tail0 = g6lc_capture_dsq_tail{idx}(*vlSelf);\n"
                + tail
                + f"    if (!g6lc_same || !g6lc_pre0.same(g6lc_pre1) || !g6lc_tail0.same(g6lc_capture_dsq_tail{idx}(*vlSelf))) {{\n"
                + "        g6lc_slot.seq_settled = false;\n"
                + "        g6lc_slot.comb_settled = false;\n"
                + "    }\n"
                + "    g6lc_slot.owner = vlSelf;\n"
                + "    g6lc_slot.d2_settled = true;\n}")

    rewritten = {}
    cold_hits = 0
    for path in plan_data["files"]:
        text = path.read_text()
        cold_hits += sum(1 for m in METHOD.finditer(text) if m[1] in cold_set)
        rewritten[path] = METHOD.sub(transform_fn, text)
    if cold_hits != len(cold_set):
        raise ValueError(f"divider cold invalidator mismatch: {cold_hits}")
    return rewritten, "\n".join(tail_helpers)


def emit_divsqrt_blocks(lines, plan_data, shadow):
    b_seq01, _, b_seq3, b_seq4, b_comb = plan_data["blocks"]
    receivers = plan_data["receivers"]

    # Block seq01: 18 calls (pairs of __0, __1)
    c_seq01 = ["    g6lc_dsq_seq_mask = 0;"]
    for i, obj in enumerate(receivers):
        c_seq01.append(
            f"    if (g6lc_dsq_slots[{i}].owner != &vlSymsp->{obj} || !g6lc_dsq_slots[{i}].seq_settled)"
            f" g6lc_dsq_seq_mask |= 1U << {i};"
        )
    if shadow:
        c_seq01.append("    g6lc_group_stats.observe(4, g6lc_dsq_seq_mask, 9);")
    else:
        c_seq01.append("    if (g6lc_dsq_seq_mask) {")
    for i, obj in enumerate(receivers):
        call0 = lines[b_seq01[2 * i][0]]
        call1 = lines[b_seq01[2 * i + 1][0]]
        flag = f"(g6lc_dsq_seq_mask & (1U << {i}))"
        c_seq01.append("    {" if shadow else f"    if {flag} {{")
        c_seq01.append(f"        auto& lane = vlSymsp->{obj};")
        c_seq01.append("        const auto before = g6lc_capture_dsq_seq(lane);")
        c_seq01.extend([call0, call1])
        c_seq01.append("        const bool same = before.same(g6lc_capture_dsq_seq(lane))"
                       " && (lane.__PVT__held_result_q == lane.__Vdly__held_result_q);")
        if shadow:
            c_seq01.append(f"        if (!{flag} && !same) std::_Exit(95);")
        c_seq01.append(f"        g6lc_dsq_slots[{i}].owner = &lane;")
        c_seq01.append(f"        g6lc_dsq_slots[{i}].seq_settled = same;")
        c_seq01.append(f"        if (!same) g6lc_dsq_slots[{i}].comb_settled = false;")
        c_seq01.append("    }")
    if not shadow:
        c_seq01.append("    }")

    # Block seq3: 9 calls (__3)
    c_seq3 = []
    for i, obj in enumerate(receivers):
        call3 = lines[b_seq3[i][0]]
        w3 = plan_data["d3_fields"][i]
        saves = " ".join(f"const auto old{j} = lane.{n};" for j, (_, n) in enumerate(w3))
        diffs = " || ".join(f"old{j} != lane.{n}" for j, (_, n) in enumerate(w3))
        c_seq3.append(f"""    {{
        auto& lane = vlSymsp->{obj};
        {saves}
{call3}
        if (g6lc_dsq_slots[{i}].owner != &lane || {diffs}) {{
            g6lc_dsq_slots[{i}].owner = &lane;
            g6lc_dsq_slots[{i}].seq_settled = false;
            g6lc_dsq_slots[{i}].comb_settled = false;
        }}
    }}""")

    # Block seq4: 9 calls (__4)
    c_seq4 = []
    if shadow:
        c_seq4.extend(lines[b_seq4[i][0]] for i in range(9))
    else:
        c_seq4.append("    if (g6lc_dsq_seq_mask) {")
        for i in range(9):
            c_seq4.append(f"        if (g6lc_dsq_seq_mask & (1U << {i})) {{ {lines[b_seq4[i][0]].strip()} }}")
        c_seq4.append("    }")

    # Block comb: 18 calls (pairs of nba_comb __0, __1)
    c_comb = ["    unsigned g6lc_dsq_comb_mask = 0;"]
    for i, obj in enumerate(receivers):
        c_comb.append(
            f"    if (g6lc_dsq_slots[{i}].owner != &vlSymsp->{obj} || !g6lc_dsq_slots[{i}].comb_settled)"
            f" g6lc_dsq_comb_mask |= 1U << {i};"
        )
    if shadow:
        c_comb.append("    g6lc_group_stats.observe(3, g6lc_dsq_comb_mask, 9);")
    else:
        c_comb.append("    if (g6lc_dsq_comb_mask) {")
    for i, obj in enumerate(receivers):
        call0 = lines[b_comb[2 * i][0]]
        call1 = lines[b_comb[2 * i + 1][0]]
        flag = f"(g6lc_dsq_comb_mask & (1U << {i}))"
        c_comb.append("    {" if shadow else f"    if {flag} {{")
        c_comb.append(f"        auto& lane = vlSymsp->{obj};")
        c_comb.append("        const auto before = g6lc_capture_dsq_comb(lane);")
        c_comb.extend([call0, call1])
        c_comb.append("        const bool same = before.same(g6lc_capture_dsq_comb(lane));")
        if shadow:
            c_comb.append(f"        if (!{flag} && !same) std::_Exit(95);")
        c_comb.append(f"        g6lc_dsq_slots[{i}].owner = &lane;")
        c_comb.append(f"        g6lc_dsq_slots[{i}].comb_settled = same;")
        c_comb.append(f"        if (!same) g6lc_dsq_slots[{i}].seq_settled = false;")
        c_comb.append("    }")
    if not shadow:
        c_comb.append("    }")

    return [
        (b_seq01[0][0], b_seq01[-1][0] + 1, "\n".join(c_seq01)),
        (b_seq3[0][0], b_seq3[-1][0] + 1, "\n".join(c_seq3)),
        (b_seq4[0][0], b_seq4[-1][0] + 1, "\n".join(c_seq4)),
        (b_comb[0][0], b_comb[-1][0] + 1, "\n".join(c_comb)),
    ]


def sram_plan(model, lines, cold_set):
    headers = {}
    for h in sorted(model.glob("*tc_sram*.h")):
        cls = h.name.removeprefix("Vtb_g6lc_apu_vgsys_").removesuffix(".h")
        flds = re.findall(r"^\s+(?:VL_OUT\w*\((\w+),[^)]+\)|[\w<>]+/\*[\d:]+\*/\s+(\w+)(?:\[\d+\])?);",
                          h.read_text(), re.M)
        headers[cls] = tuple(a or b for a, b in flds if (a or b) != "sram")

    hot_defs = {}
    slow_files = []
    seen_cold = set()
    for path in sorted(model.glob("*tc_sram*__DepSet*.cpp")):
        text = path.read_text()
        has_cold = False
        for m in METHOD.finditer(text):
            if m[1] in cold_set:
                seen_cold.add(m[1])
                has_cold = True
            elif "___nba_sequent" in m[1]:
                cls = path.name.removeprefix("Vtb_g6lc_apu_vgsys_").split("__DepSet")[0]
                body = m[0].split("    // Body\n", 1)[1]
                if re.search(r"\bVL_(?!DBG|DEBUG|ASSIGNSEL_WI\b)\w+\(", body):
                    raise ValueError(f"unexpected macro in {m[1]}")
                rst = re.search(r"^    if \((vlSymsp->TOP\.\w+)\) \{", body, re.M)
                reqs = [x for x in sorted(set(re.findall(r"vlSymsp->TOP\.(\w+)", body))) if "req" in x]
                if not rst or len(reqs) != 1:
                    raise ValueError(f"unreviewed SRAM control in {m[1]}")
                hot_defs[m[1]] = (rst[1], "vlSymsp->TOP." + reqs[0], headers[cls])
        if has_cold:
            slow_files.append(path)
    if seen_cold != cold_set or len(hot_defs) != 74:
        raise ValueError("incomplete SRAM cold or hot coverage")

    calls = []
    for i, line in enumerate(lines):
        if (m := CALL.fullmatch(line)) and m[1] in hot_defs:
            rst, req, outs = hot_defs[m[1]]
            calls.append(SramSite(i, line, m[2], rst, req, outs))
    blocks = []
    for site in calls:
        if blocks and blocks[-1][-1].line == site.line - 1:
            blocks[-1].append(site)
        else:
            blocks.append([site])
    if [len(b) for b in blocks] != [2, 16, 56]:
        raise ValueError(f"unexpected SRAM block sizes {[len(b) for b in blocks]}")
    for b in blocks:
        if len({s.rst for s in b}) != 1 or len(b) > 64:
            raise ValueError("mixed reset or oversized SRAM block")
    return blocks, slow_files, [s.receiver for s in calls]


def emit_sram_blocks(blocks, shadow):
    edits = []
    for b_idx, sites in enumerate(blocks):
        n = len(sites)
        rst = sites[0].rst
        all_ones = f"0x{(1 << n) - 1:x}ULL"
        terms = " | ".join(f"(uint64_t({s.req} != 0U) << {k}U)" for k, s in enumerate(sites))
        code = [
            "    {",
            f"        const uint64_t req_mask = {terms};",
            f"        const uint64_t run_mask = (!{rst} || g6lc_sram_owner[{b_idx}] != vlSelf)"
            f" ? {all_ones} : (g6lc_sram_dirty[{b_idx}] | req_mask);",
            f"        g6lc_sram_owner[{b_idx}] = vlSelf;",
            f"        g6lc_sram_dirty[{b_idx}] = (!{rst}) ? {all_ones} : req_mask;",
        ]
        if shadow:
            code.append(f"        g6lc_group_stats.observe({5 + b_idx}, run_mask, {n});")
            for k, s in enumerate(sites):
                code.append("        {")
                for j, field in enumerate(s.outputs):
                    ref = f"vlSymsp->{s.receiver}.{field}"
                    code.append(f"            unsigned char old{j}[sizeof({ref})];"
                                f" std::memcpy(old{j}, &{ref}, sizeof old{j});")
                code.append("    " + s.call)
                for j, field in enumerate(s.outputs):
                    ref = f"vlSymsp->{s.receiver}.{field}"
                    code.append(f"            if (!(run_mask & (1ULL << {k}U)) && "
                                f"std::memcmp(old{j}, &{ref}, sizeof old{j}))"
                                " std::_Exit(97);")
                code.append("        }")
        else:
            code.append("        if (run_mask) {")
            for k, s in enumerate(sites):
                code.append(f"            if (run_mask & (1ULL << {k}U)) {{ {s.call.strip()} }}")
            code.append("        }")
        code.append("    }")
        edits.append((sites[0].line, sites[-1].line + 1, "\n".join(code)))
    return edits


def rast_fma_plan(model, lines, cold_set):
    header, = model.glob("*fpnew_fma__pi12.h")
    fields = [name for _, name in re.findall(r"([\w<>]+)/\*[\d:]+\*/\s+(\w+);", header.read_text())]
    if len(fields) != 16:
        raise ValueError("unexpected raster FMA header")
    cpp_files = sorted(model.glob("*fpnew_fma__pi12*__DepSet*.cpp"))
    hot_defs = {}
    cold_files = []
    seen_cold = set()
    for path in cpp_files:
        text = path.read_text()
        has_cold = False
        for m in METHOD.finditer(text):
            if m[1] in cold_set:
                seen_cold.add(m[1])
                has_cold = True
            elif "___nba_sequent" in m[1]:
                hot_defs[m[1]] = m[0].split("    // Body\n", 1)[1]
        if has_cold:
            cold_files.append(path)
    if seen_cold != cold_set or len(hot_defs) != 3:
        raise ValueError("incomplete raster FMA function set")

    p_calls = [(i, m[1], m[2]) for i, line in enumerate(lines)
               if (m := CALL.fullmatch(line)) and m[1] in hot_defs]
    if len(p_calls) != 4 or p_calls[1][0] != p_calls[0][0] + 1 or p_calls[3][0] != p_calls[2][0] + 1:
        raise ValueError("unexpected raster FMA schedule")
    receivers = [p_calls[0][2], p_calls[1][2]]
    if [p_calls[2][2], p_calls[3][2]] != receivers or len(set(receivers)) != 2:
        raise ValueError("unpaired raster FMA receivers")

    ext_inputs = []
    for idx in range(2):
        body0 = hot_defs[p_calls[idx][1]]
        if re.search(r"\bVL_(?:STOP|WRITE|FATAL|RAND|FINISH)", body0):
            raise ValueError("side effect in raster FMA")
        ext = sorted(set(re.findall(r"vlSymsp->TOP\.(\w+)", body0)))
        ops = [x for x in ext if x.endswith("ops")]
        op = [x for x in ext if x.endswith("_op")]
        mod = [x for x in ext if x.endswith("mod_q")]
        if len(ext) != 3 or len(ops) != 1 or len(op) != 1 or len(mod) != 1:
            raise ValueError(f"unexpected raster FMA inputs {ext}")
        ext_inputs.append((ops[0], op[0], mod[0]))

    lzc_calls = [(i, m[1], m[2]) for i, line in enumerate(lines)
                 if (m := CALL.fullmatch(line)) and m[2] in {r + "__i_lzc" for r in receivers}]
    if (len(lzc_calls) != 2 or lzc_calls[1][0] != lzc_calls[0][0] + 1
            or [c[2] for c in lzc_calls] != [r + "__i_lzc" for r in receivers]):
        raise ValueError("unexpected raster FMA LZC schedule")
    return dict(
        cold_files=cold_files,
        receivers=receivers,
        ext_inputs=ext_inputs,
        stage0=(p_calls[0][0], [lines[p_calls[0][0]], lines[p_calls[1][0]]]),
        lzc=(lzc_calls[0][0], [lines[lzc_calls[0][0]], lines[lzc_calls[1][0]]]),
        stage1=(p_calls[2][0], [lines[p_calls[2][0]], lines[p_calls[3][0]]]),
        fields=fields,
    )


def emit_rast_fma_blocks(rplan, shadow):
    recvs = rplan["receivers"]
    exts = rplan["ext_inputs"]
    fields = rplan["fields"]

    def key_expr(k):
        ops, op, mod = exts[k]
        obj = "vlSymsp->" + recvs[k]
        o = "vlSymsp->TOP." + ops
        return (f"(__uint128_t({o}[0U]) | (__uint128_t({o}[1U]) << 32) | (__uint128_t({o}[2U]) << 64)"
                f" | (__uint128_t(((vlSymsp->TOP.{op} & 15U) | ((vlSymsp->TOP.{mod} & 1U) << 4)"
                f" | ((({obj}.__VdfgTmp_h4c468f83__0[2U] >> 12) & 1U) << 5))) << 96))")

    s0 = ["    g6lc_rast_mask = 0;"]
    for k, obj in enumerate(recvs):
        s0.append(f"    {{ const __uint128_t k = {key_expr(k)};"
                  f" if (!g6lc_rast_slots[{k}].valid || g6lc_rast_slots[{k}].owner != &vlSymsp->{obj}"
                  f" || g6lc_rast_slots[{k}].key != k) g6lc_rast_mask |= 1U << {k}; }}")
    if shadow:
        s0.append("    g6lc_group_stats.observe(8, g6lc_rast_mask, 2);")
        for k, obj in enumerate(recvs):
            s0.append("    {")
            for j, f in enumerate(fields):
                ref = f"vlSymsp->{obj}.{f}"
                s0.append(f"        unsigned char old{j}[sizeof({ref})];"
                          f" std::memcpy(old{j}, &{ref}, sizeof old{j});")
            s0.append(rplan["stage0"][1][k])
            for j, f in enumerate(fields):
                if f in ("__PVT__round_sticky_bits", "__PVT__pre_round_abs", "__PVT__rounded_abs"):
                    continue
                ref = f"vlSymsp->{obj}.{f}"
                s0.append(f"        if (!(g6lc_rast_mask & (1U << {k})) && "
                          f"std::memcmp(old{j}, &{ref}, sizeof old{j})) std::_Exit(98);")
            s0.append("    }")
    else:
        s0.append("    if (g6lc_rast_mask) {")
        for k in range(2):
            s0.append(f"        if (g6lc_rast_mask & (1U << {k})) {{ {rplan['stage0'][1][k].strip()} }}")
        s0.append("    }")

    slzc = []
    if shadow:
        for k, obj in enumerate(recvs):
            lzc_obj = obj + "__i_lzc"
            slzc.append(f"    {{ const auto c0 = vlSymsp->{lzc_obj}.__PVT__cnt_o;"
                        f" const auto e0 = vlSymsp->{lzc_obj}.__PVT__empty_o;")
            slzc.append(rplan["lzc"][1][k])
            slzc.append(f"      if (!(g6lc_rast_mask & (1U << {k})) && "
                        f"(c0 != vlSymsp->{lzc_obj}.__PVT__cnt_o || e0 != vlSymsp->{lzc_obj}.__PVT__empty_o))"
                        " std::_Exit(98); }")
    else:
        slzc.append("    if (g6lc_rast_mask) {")
        for k in range(2):
            slzc.append(f"        if (g6lc_rast_mask & (1U << {k})) {{ {rplan['lzc'][1][k].strip()} }}")
        slzc.append("    }")

    s1 = []
    if shadow:
        for k, obj in enumerate(recvs):
            s1.append("    {")
            for j, f in enumerate(("__PVT__round_sticky_bits", "__PVT__pre_round_abs", "__PVT__rounded_abs")):
                s1.append(f"        const auto r{j} = vlSymsp->{obj}.{f};")
            s1.append(rplan["stage1"][1][k])
            for j, f in enumerate(("__PVT__round_sticky_bits", "__PVT__pre_round_abs", "__PVT__rounded_abs")):
                s1.append(f"        if (!(g6lc_rast_mask & (1U << {k})) && r{j} != vlSymsp->{obj}.{f})"
                          " std::_Exit(98);")
            s1.append(f"        g6lc_rast_slots[{k}] = {{&vlSymsp->{obj}, true, {key_expr(k)}}};")
            s1.append("    }")
    else:
        s1.append("    if (g6lc_rast_mask) {")
        for k, obj in enumerate(recvs):
            s1.append(f"        if (g6lc_rast_mask & (1U << {k})) {{ {rplan['stage1'][1][k].strip()}"
                      f" g6lc_rast_slots[{k}] = {{&vlSymsp->{obj}, true, {key_expr(k)}}}; }}")
        s1.append("    }")

    return [
        (rplan["stage0"][0], rplan["stage0"][0] + 2, "\n".join(s0)),
        (rplan["lzc"][0], rplan["lzc"][0] + 2, "\n".join(slzc)),
        (rplan["stage1"][0], rplan["stage1"][0] + 2, "\n".join(s1)),
    ]


def max_grouped(model, files, out, regions, slots, generate, owners_path):
    cold_map = verify_family_ownership(owners_path)
    root, = model.glob("*root__DepSet*__14.cpp")
    ctor, = model.glob("*lzc__W33_M1*__DepSet*__Slow.cpp")
    definitions = {m[1]: m[0] for p in [*files, *model.glob("*lzc__W33_M1*__?.cpp")]
                   for m in FUNCTION.finditer(p.read_text())}
    lines = root.read_text().splitlines()
    fp_groups = collect(lines, definitions, regions, slots)
    dplan = divsqrt_plan(model, lines, cold_map["fpnew_divsqrt_th_32__pi13"])
    sram_blocks, sram_slow, sram_recvs = sram_plan(model, lines, cold_map["tc_sram__"])
    rplan = rast_fma_plan(model, lines, cold_map["fpnew_fma__pi12"])

    verify_no_direct_member_writes(
        model,
        [*dplan["receivers"], *sram_recvs, *rplan["receivers"],
         *(r + "__i_lzc" for r in rplan["receivers"])],
    )

    extra_files = [root, ctor, *dplan["files"], *sram_slow, *rplan["cold_files"]]
    for p in extra_files:
        if p not in files:
            files.append(p)

    _, tail_structs = rewrite_divsqrt_units(dplan, cold_map["fpnew_divsqrt_th_32__pi13"], False)
    with (out / "fma.h").open("a") as header:
        header.write('#include <cstring>\n')
        header.write("""
struct G6lcDsqSlot { const void* owner; bool seq_settled; bool comb_settled; bool d2_settled; };
inline thread_local G6lcDsqSlot g6lc_dsq_slots[9]{};
inline void g6lc_dsq_invalidate() {
    for (auto& s : g6lc_dsq_slots) s = {};
}
inline thread_local const void* g6lc_sram_owner[3]{};
inline thread_local uint64_t g6lc_sram_dirty[3]{0x3ULL, 0xffffULL, 0xffffffffffffffULL};
inline void g6lc_sram_invalidate() {
    for (auto& o : g6lc_sram_owner) o = nullptr;
    g6lc_sram_dirty[0] = 0x3ULL;
    g6lc_sram_dirty[1] = 0xffffULL;
    g6lc_sram_dirty[2] = 0xffffffffffffffULL;
}
struct G6lcRastSlot { const void* owner; bool valid; __uint128_t key; };
inline thread_local G6lcRastSlot g6lc_rast_slots[2]{};
inline void g6lc_rast_invalidate() {
    for (auto& r : g6lc_rast_slots) r = {};
}
inline thread_local bool g6lc_round_valid = false;
""")
        header.write(snap_struct("G6lcDsqSeqSnap", "g6lc_capture_dsq_seq", dplan["seq_fields"]))
        header.write(snap_struct("G6lcDsqCombSnap", "g6lc_capture_dsq_comb", dplan["comb_fields"]))
        header.write(snap_struct("G6lcDsqPreSnap", "g6lc_capture_dsq_pre", dplan["pre_fields"]))
        header.write(tail_structs + "\n")
        header.write("""
#ifdef G6LC_FP_SHADOW
struct G6lcGroupStats {
    unsigned long long calls[9]{}, idle[9]{}, active[9]{}, mixed[9]{};
    void observe(unsigned i, uint64_t mask, unsigned n) {
        ++calls[i];
        idle[i] += !mask;
        const unsigned count = __builtin_popcountll(mask);
        active[i] += count;
        mixed[i] += count && count < n;
    }
    ~G6lcGroupStats() {
        for (int i = 0; i < 9; ++i) if (calls[i])
            std::fprintf(stderr, "GROUP %d calls=%llu idle=%llu active=%llu mixed=%llu\\n",
                         i, calls[i], idle[i], active[i], mixed[i]);
    }
};
inline G6lcGroupStats g6lc_group_stats;
#endif
""")

    eval_nba_line = lines.index("void Vtb_g6lc_apu_vgsys___024root___eval_nba(Vtb_g6lc_apu_vgsys___024root* vlSelf) {")

    def units(mode):
        shadow = mode in ("shadow", "stale")
        result = generate(mode)
        dsq_units, _ = rewrite_divsqrt_units(dplan, cold_map["fpnew_divsqrt_th_32__pi13"], shadow)
        result.update(dsq_units)

        sram_inv = 0
        for path in sram_slow:
            def inv_sram(m):
                nonlocal sram_inv
                if m[1] in cold_map["tc_sram__"]:
                    sram_inv += 1
                    return m[0].replace("{\n", "{\n    g6lc_sram_invalidate();\n", 1)
                return m[0]
            result[path] = METHOD.sub(inv_sram, path.read_text())
        if sram_inv != len(cold_map["tc_sram__"]):
            raise ValueError(f"SRAM cold invalidator mismatch: {sram_inv}")

        rast_inv = 0
        for path in rplan["cold_files"]:
            def inv_rast(m):
                nonlocal rast_inv
                if m[1] in cold_map["fpnew_fma__pi12"]:
                    rast_inv += 1
                    return m[0].replace("{\n", "{\n    g6lc_rast_invalidate();\n", 1)
                return m[0]
            result[path] = METHOD.sub(inv_rast, path.read_text())
        if rast_inv != len(cold_map["fpnew_fma__pi12"]):
            raise ValueError(f"raster FMA cold invalidator mismatch: {rast_inv}")

        edits = []
        for (family, stage), sites in fp_groups.items():
            if family == "nc" and stage == "consume":
                continue
            edits.append((sites[0].line, sites[-1].line + 1, emit_group(family, stage, sites, shadow)))
        edits.extend(emit_divsqrt_blocks(lines, dplan, shadow))
        edits.extend(emit_sram_blocks(sram_blocks, shadow))
        edits.extend(emit_rast_fma_blocks(rplan, shadow))

        edits.sort()
        for prev, curr in zip(edits, edits[1:]):
            if prev[1] > curr[0] or prev[0] <= eval_nba_line:
                raise ValueError(f"overlapping or out-of-bounds NBA edits: {prev[:2]} vs {curr[:2]}")

        source = lines.copy()
        for start, end, body in reversed(edits):
            source[start:end] = [body]
        source[eval_nba_line] += "\n    unsigned g6lc_dsq_seq_mask = 0, g6lc_rast_mask = 0;"
        result[root] = "\n".join(source) + "\n"

        text = ctor.read_text()
        if text.count("    vlSelf->__PVT__cnt_o = 0;") != 1:
            raise ValueError("unexpected LZC constructor")
        result[ctor] = text.replace(
            "    vlSelf->__PVT__cnt_o = 0;",
            "    g6lc_round_valid = false;\n    g6lc_rast_invalidate();\n    vlSelf->__PVT__cnt_o = 0;",
        )
        return result

    return units
