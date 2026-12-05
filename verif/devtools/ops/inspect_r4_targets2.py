#!/usr/bin/env python3
"""Check:
1. Sample `other:top` triggers in ___eval_triggers__act (what are those 1,315 triggers?!)
2. Exact consumers of i_rs1_last_raw.valid_o and u_recover outputs (demand-gateable?)
3. Full fixed-point assert-cone-gate coverage (allowing dead-only `if` blocks & local temps!)
4. Exact structure of gen_upd[*].lf1, gen_pool[*].lsel, i_bank.wk_h3, and i_bank.e_d
"""
import re, subprocess
from collections import Counter, defaultdict
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
R3 = Path("/tmp/clkskip-work/sentinel-r3/src")
R2 = Path("/tmp/clkskip-work/sentinel-r2/src")
OVL = M / "hyp8-packed-tiled"

classes = (M / "Vg6lc_testharness_classes.mk").read_text()
all_tus = sorted(set(re.findall(
    r"^[ \t]*(Vg6lc_testharness\w*__DepSet_\w+)[ \t]*\\?[ \t]*$", classes, re.M | re.ASCII
)))

def tu_path(n):
    for d in (R3, R2, OVL, M):
        p = d / f"{n}.cpp"
        if p.is_file(): return p
    return M / f"{n}.cpp"

print("=== 1. SAMPLE 12 OF THE 1,315 'other:top' TRIGGERS IN ___eval_triggers__act ===", flush=True)
for n in all_tus:
    if "___024root" not in n: continue
    txt = tu_path(n).read_text(errors="replace")
    if "___eval_triggers__act(" in txt and "{" in txt:
        idx = txt.find("___eval_triggers__act(")
        end = txt.find("\n}\n", idx)
        body = txt[idx:end]
        trigs = re.findall(r"__VactTriggered\.at\([^)]+\)\s*=\s*[^;]+;", body)
        other = [t for t in trigs if "__DOT__" not in t]
        print(f"  other_top count={len(other)} / {len(trigs)}", flush=True)
        for t in other[:10]:
            print("   ", re.sub(r"\s+", " ", t)[:160])
        # Also count how many triggers fire on __Vtrigprevexpr vs __Vtrigrprev
        print("  contains Vtrigprevexpr:", sum(1 for t in trigs if "Vtrigprevexpr" in t),
              "Vtrigrprev:", sum(1 for t in trigs if "Vtrigrprev" in t),
              "VL_NEQ_W:", body.count("VL_NEQ_W"),
              "neq():", body.count(".neq("),
              "!=:", sum(1 for t in trigs if "!=" in t))
        break

print("\n=== 2. WHO READS i_rs1_last_raw__valid_o AND u_recover OUTPUTS? ===", flush=True)
core_tus = [n for n in all_tus if "g6lc_core" in n and "__Slow" not in n]
for pat in ("i_rs1_last_raw__valid_o", "u_recover__DOT__t1_aval_s", "u_recover__DOT__t1_faval_s"):
    hits = []
    for n in core_tus:
        txt = tu_path(n).read_text(errors="replace")
        if pat not in txt: continue
        for m in re.finditer(r"[^\n]*" + re.escape(pat) + r"[^\n]*", txt):
            ln = m.group(0).strip()
            if "=" in ln and pat in ln.split("=", 1)[1]:
                hits.append((n.split("__")[-1], ln[:140]))
            elif "if (" in ln or "?" in ln:
                hits.append((n.split("__")[-1], ln[:140]))
    print(f"  {pat}: {len(hits)} RHS/cond lines; sample 4:", flush=True)
    for h in hits[:4]:
        print("   ", h)

print("\n=== 3. INSPECT ONE COMPLETE STATEMENT OF gen_upd.lf1, gen_pool.lsel, i_bank.wk_h3 ===", flush=True)
for label, pat in [
    ("gen_upd.lf1", "gen_upd__BRA__0__KET____DOT__lf1"),
    ("gen_pool.lsel", "gen_pool__BRA__0__KET____DOT__lsel"),
    ("i_bank.wk_h3", "i_bank__DOT__wk_h3"),
    ("gen_st2_eq.ref_h", "gen_st2_eq__DOT__ref_h"),
]:
    for n in core_tus:
        txt = tu_path(n).read_text(errors="replace")
        if pat in txt:
            m = re.search(r"    vlSelf->[^\n;]*" + re.escape(pat) + r"[^;]{0,700};", txt)
            if m:
                print(f"\n  --- {label} ({n}) ---")
                print("   ", re.sub(r"\s+", " ", m.group(0))[:340])
                break
