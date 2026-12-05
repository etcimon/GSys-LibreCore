#!/usr/bin/env python3
"""1. Compute exact fixed-point assert-only variable cone in g6lc_core__pi37 (sentinel-r3).
2. Check how much of perf_r3 dynamic insns/cycles sits in assert-only cones!
3. Check why ___eval_triggers__act has 2,224 triggers (count by signal type).
4. Check if u_recover outputs (t1_aval_s/t1_faval_s/t1_mk_s/t1_fmk_s) are read only under recover_i!
"""
import re, subprocess
from collections import Counter, defaultdict
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
R3 = Path("/tmp/clkskip-work/sentinel-r3/src")
R2 = Path("/tmp/clkskip-work/sentinel-r2/src")
OVL = M / "hyp8-packed-tiled"

# Collect active TUs (prefer R3 > R2 > OVL > M)
classes = (M / "Vg6lc_testharness_classes.mk").read_text()
all_tus = sorted(set(re.findall(
    r"^[ \t]*(Vg6lc_testharness\w*__DepSet_\w+)[ \t]*\\?[ \t]*$", classes, re.M | re.ASCII
)))

def tu_path(n):
    for d in (R3, R2, OVL, M):
        p = d / f"{n}.cpp"
        if p.is_file():
            return p
    return M / f"{n}.cpp"

# 1. Inspect 2,224 triggers in ___eval_triggers__act
print("=== 1. BREAKDOWN OF 2,224 TRIGGERS IN ___eval_triggers__act ===", flush=True)
for n in all_tus:
    if "___024root" not in n: continue
    txt = tu_path(n).read_text(errors="replace")
    if "___eval_triggers__act(" in txt and "{" in txt:
        idx = txt.find("___eval_triggers__act(")
        end = txt.find("\n}\n", idx)
        body = txt[idx:end]
        trig_lines = re.findall(r"__VactTriggered\.at\([^)]+\)\s*=\s*[^;]+;", body)
        cats = Counter()
        for tl in trig_lines:
            if "clk" in tl or "rst" in tl or "reset" in tl:
                cats["clock_or_reset"] += 1
            elif "!=" in tl and "Vtrigprev" in tl:
                if "gen_core" in tl:
                    cats["hybrid_core_var"] += 1
                else:
                    cats["hybrid_uncore_var"] += 1
            elif "^" in tl or "&" in tl:
                cats["edge_other"] += 1
            else:
                cats["other"] += 1
        print(f"  total={len(trig_lines)} cats={dict(cats)}", flush=True)
        # Print 8 sample hybrid_core_var triggers
        hyb = [tl for tl in trig_lines if "!=" in tl and "Vtrigprev" in tl and "gen_core" in tl]
        for h in hyb[:8]:
            print("   ", re.sub(r"\s+", " ", h)[:145])
        break

# 2. Check ALL occurrences of ref_* / equiv / _eq__DOT__ref / assertOn() in core TUs vs perf_r3
print("\n=== 2. DYNAMIC SHARE OF ASSERT-ONLY / REF / EQUIV FUNCTIONS IN PERF_R3 ===", flush=True)
rep = Path("/tmp/clkskip-work/perf_r3/report.txt").read_text(errors="replace")
secs = rep.split("# Samples:")
insns_rows, cyc_map = [], {}
for sec in secs[1:]:
    m_ev = re.search(r"of event '([^']+)'", sec)
    if not m_ev: continue
    for ln in sec.splitlines():
        m = re.match(r"^\s*([0-9.]+)%\s+\[.\]\s+(\S+)", ln)
        if not m: continue
        pct, sym = float(m.group(1)), m.group(2).split("(")[0]
        if m_ev.group(1) == "instructions:u": insns_rows.append((pct, sym))
        else: cyc_map[sym] = pct

# Quick check: in all g6lc_core TUs, classify every vlSelf->VAR into:
#   - touched in non-core TU (root/cluster/hart/TB) -> PINNED LIVE
#   - read outside `if (VL_UNLIKELY(vlSymsp->_vm_contextp__->assertOn()))` -> LIVE (unless only read by dead vars!)
# For a fast first pass, let's check ALL vars matching `ref_|_ref\b|_eq__DOT__|equiv` and see if ANY of them
# is ever read outside assertOn() or outside another ref/equiv var!
hdr = (M / "Vg6lc_testharness_g6lc_core__pi37.h").read_text()
all_core_vars = set(re.findall(r"(?:VlWide<\d+>|VlUnpacked<[^>]+>|CData|SData|IData|QData)/\*[^*]*\*/\s+(\w+);", hdr))
print(f"  Total member vars in g6lc_core__pi37.h: {len(all_core_vars)}", flush=True)

# Check non-core TUs (root, cluster, hart, Slow, hyp8_tb.cpp) for any referenced core vars
extern_refs = set()
for n in all_tus:
    if "g6lc_core" in n: continue
    txt = tu_path(n).read_text(errors="replace")
    extern_refs.update(re.findall(r"\.(__PVT__\w+|__Vdly__\w+|__V\w+)\b", txt))
tb_p = M.parent / "source/verif/regress/remote/hyp8/hyp8_tb.cpp"
if tb_p.is_file():
    extern_refs.update(re.findall(r"(__PVT__\w+)", tb_p.read_text(errors="replace")))
print(f"  Core vars referenced externally (root/cluster/hart/TB): {len(extern_refs & all_core_vars)}", flush=True)

# Build exact def->uses graph across all g6lc_core fast TUs (excluding inside assertOn() blocks!)
def strip_assert_blocks(src):
    if "->assertOn()" not in src:
        return src
    out = []
    pos = 0
    pat = re.compile(r"if \((?:VL_UNLIKELY\()?vlSymsp->_vm_contextp__->assertOn\(\)\)?\) \{")
    for m in pat.finditer(src):
        if m.start() < pos:
            continue
        out.append(src[pos:m.start()])
        # find matching '}'
        d = 0
        end = m.end() - 1
        for i in range(m.end() - 1, len(src)):
            if src[i] == "{": d += 1
            elif src[i] == "}":
                d -= 1
                if d == 0:
                    end = i + 1
                    break
        pos = end
    out.append(src[pos:])
    return "".join(out)

# Parse statements in all core TUs (after stripping assertOn blocks!)
# A variable `v` is ROOT_LIVE if:
#   - v in extern_refs (or __Vcellout__ / __Vcellinp__ / public / rvfi)
#   - v is read in an `if`/`switch`/loop condition, function call arg, VL_WRITEF, or non-vlSelf LHS
# Otherwise, for every `vlSelf->LHS[...] = RHS;` statement: LHS depends on all vlSelf->X in RHS!
root_live = set(extern_refs & all_core_vars)
for v in all_core_vars:
    if any(tok in v for tok in ("__Vcellout__", "__Vcellinp__", "rvfi", "tohost", "commit_instr", "debug_")):
        root_live.add(v)

# Map each var -> set of vars it reads in its definitions
var_deps = defaultdict(set)
var_write_funcs = defaultdict(set)
core_tus = [n for n in all_tus if "g6lc_core" in n and "__Slow" not in n]

stmt_assign_re = re.compile(r"^\s+vlSelf->(\w+)(?:\[[^\]]+\])*\s*=\s*(.+);", re.S)

for n in core_tus:
    raw = tu_path(n).read_text(errors="replace")
    clean = strip_assert_blocks(raw)
    # Split into functions
    funcs = re.split(r"\n(?=(?:VL_INLINE_OPT )?void Vg6lc_testharness_)", clean)
    for ftxt in funcs:
        fm = re.match(r"(?:VL_INLINE_OPT )?void\s+(\w+)\(", ftxt)
        if not fm: continue
        fname = fm.group(1)
        bi = ftxt.find("// Body")
        if bi == -1: continue
        body = ftxt[bi+7:]
        # Split body into statements roughly by ';' (conservative: any if/for/while header pins its condition vars!)
        # Extract all control-flow condition vars -> root_live
        for cm in re.finditer(r"\b(?:if|while|switch)\s*\(", body):
            d = 0
            c_end = cm.end()
            for i in range(cm.end() - 1, len(body)):
                if body[i] == "(": d += 1
                elif body[i] == ")":
                    d -= 1
                    if d == 0: c_end = i; break
            cond_txt = body[cm.end():c_end]
            for v in re.findall(r"vlSelf->(\w+)", cond_txt):
                if v in all_core_vars:
                    root_live.add(v)
        # Extract VL_WRITEF / VL_STOP / vlSymsp-> writes -> root_live
        for cm in re.finditer(r"(?:VL_WRITEF|VL_STOP|vlSymsp->)[^;]+;", body):
            for v in re.findall(r"vlSelf->(\w+)", cm.group(0)):
                if v in all_core_vars:
                    root_live.add(v)
        # For each assignment `vlSelf->LHS... = RHS;`
        for sm in re.finditer(r"(?:^|\n)[ \t]+vlSelf->(\w+)(?:\[[^\n;]*?\])*\s*=\s*([^;]+);", body):
            lhs = sm.group(1)
            rhs = sm.group(2)
            if lhs not in all_core_vars:
                continue
            var_write_funcs[lhs].add(fname)
            for v in re.findall(r"vlSelf->(\w+)", rhs):
                if v in all_core_vars and v != lhs:
                    var_deps[lhs].add(v)
        # Also any VL_*_W(..., vlSelf->LHS, ...) helper calls: conservatively mark all args root_live
        for sm in re.finditer(r"\bVL_[A-Z0-9_]+\([^;]+\);", body):
            for v in re.findall(r"vlSelf->(\w+)", sm.group(0)):
                if v in all_core_vars:
                    root_live.add(v)
        # Also any local temp reads of vlSelf->X: conservatively mark root_live
        for sm in re.finditer(r"(?:^|\n)[ \t]+(?:__V\w+|CData|SData|IData|QData|uint\w+|const )\s*[^;]*vlSelf->(\w+)[^;]*;", body):
            for v in re.findall(r"vlSelf->(\w+)", sm.group(0)):
                if v in all_core_vars:
                    root_live.add(v)

# Propagate liveness backward from root_live through var_deps
live = set(root_live)
work = list(live)
while work:
    u = work.pop()
    for dep in var_deps.get(u, ()):
        if dep not in live:
            live.add(dep)
            work.append(dep)

dead_assert_only = all_core_vars - live
# Count only dead vars that are actually written in at least one fast function!
written_dead = {v for v in dead_assert_only if v in var_write_funcs}
print(f"  Live vars: {len(live)} / {len(all_core_vars)}", flush=True)
print(f"  PROVEN ASSERT-ONLY (dead under +noassert) written vars: {len(written_dead)}", flush=True)
# Sample names
sample_dead = sorted(written_dead)
print("  Sample proven assert-only vars:", flush=True)
for v in sample_dead[:25]:
    print("   ", v)

# Estimate dynamic instruction & cycle share of functions that write predominantly dead vars!
dead_funcs = set()
for v in written_dead:
    dead_funcs |= var_write_funcs[v]
live_funcs = set()
for v in live:
    live_funcs |= var_write_funcs.get(v, set())
pure_dead_funcs = dead_funcs - live_funcs
mixed_dead_funcs = dead_funcs & live_funcs

pure_i = sum(pct for pct, fn in insns_rows if fn in pure_dead_funcs)
pure_c = sum(cyc_map.get(fn, 0.0) for _, fn in insns_rows if fn in pure_dead_funcs)
mix_i = sum(pct for pct, fn in insns_rows if fn in mixed_dead_funcs)
mix_c = sum(cyc_map.get(fn, 0.0) for _, fn in insns_rows if fn in mixed_dead_funcs)
print(f"\n  PURE assert-only functions ({len(pure_dead_funcs)}): {pure_i:.2f}% insns | {pure_c:.2f}% cycles", flush=True)
print(f"  MIXED (contain assert-only writes) ({len(mixed_dead_funcs)}): {mix_i:.2f}% insns | {mix_c:.2f}% cycles", flush=True)
