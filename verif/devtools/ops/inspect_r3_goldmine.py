#!/usr/bin/env python3
"""Inspect the top untouched hotspots in the 1,218 cyc/s sentinel-r3 model:
1. Shadow reference/equiv checkers (ref_h, r127_ref_lone, ref_dwait_scan, *_ref_*)
2. ooo_iq (i_bank.e_q, lf1, lf2, e_d, cnt_q, wk_h3, pend_rec_q)
3. ooo_rename (u_recover.t1_faval_s, gen_pool[*].lsel/lix/oh, sel_nrec.acc, gen_gm[*].col)
4. ___eval_triggers__act + __memcmp_evex_movbe (what is being memcmp'd?)
5. i_rs1_last_raw.same_rd_as_rs + i_issue_read_operands.rd_list + i_sb_lifecycle
6. MTask graph: why is parallelism factor = 1 across 4 cores?
"""
import re, subprocess
from collections import Counter
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
R3 = Path("/tmp/clkskip-work/sentinel-r3/src")
R2 = Path("/tmp/clkskip-work/sentinel-r2/src")
OVL = M / "hyp8-packed-tiled"

def find_tu(pat):
    for d in (R3, R2, OVL, M):
        g = subprocess.run(["grep", "-rl", pat, str(d), "--include=*DepSet*.cpp"],
                           capture_output=True, text=True)
        files = g.stdout.splitlines()
        if files:
            return files
    return []

print("=== 1. SHADOW / REF / EQUIV CHECKERS IN GENERATED CORE C++ ===", flush=True)
# Check how many variables/TUs match ref_ / equiv / _eq__DOT__ref
hdr = (M / "Vg6lc_testharness_g6lc_core__pi37.h").read_text()
ref_vars = re.findall(r"(?:VlWide<\d+>|CData|SData|IData|QData)/\*[^*]*\*/\s+(\w*(?:_ref\b|_ref_|ref_h|ref_dwait|ref_lone|equiv)\w*);", hdr)
print(f"  Found {len(ref_vars)} ref/equiv member vars in g6lc_core__pi37.h:", flush=True)
for v in ref_vars[:25]:
    print("   ", v)

# Check where gen_st2_eq__DOT__ref_h is READ across all TUs!
for sig in ("gen_st2_eq__DOT__ref_h", "r127_ref_lone", "ref_dwait_scan", "p_t1_iqleg_ref"):
    g = subprocess.run(["grep", "-rn", sig, str(M), "--include=*DepSet*.cpp"],
                       capture_output=True, text=True)
    lines = g.stdout.splitlines()
    tus = sorted({ln.split(":")[0] for ln in lines})
    # Show any lines mentioning sig near assertOn or VL_WRITEF or VL_STOP_MT
    print(f"\n  Signal {sig}: {len(lines)} lines across {len(tus)} TUs", flush=True)
    for ln in lines[:6]:
        print("    ex:", ln.split(":", 2)[-1].strip()[:145])

print("\n=== 2. INSPECT ___eval_triggers__act (5.69% insns!) ===", flush=True)
for p in sorted(M.glob("*___024root__DepSet_*.cpp")):
    txt = p.read_text(errors="replace")
    if "___eval_triggers__act(" in txt and "{" in txt:
        idx = txt.find("___eval_triggers__act(")
        end = txt.find("\n}\n", idx)
        body = txt[idx:end]
        n_at = body.count("__VactTriggered.at(")
        n_neqw = body.count("VL_NEQ_W(")
        n_memcmp = body.count("memcmp")
        # Find widest VL_NEQ_W sizes
        w_sizes = Counter(int(x) for x in re.findall(r"VL_NEQ_W\((\d+),", body))
        print(f"  {p.name}: total_triggers={n_at} VL_NEQ_W={n_neqw} memcmp={n_memcmp}")
        print(f"  VL_NEQ_W word widths (words: count): {w_sizes.most_common(12)}")
        # Print top widest triggers
        for m in re.finditer(r"VL_NEQ_W\((\d+),\s*([^,]+),\s*([^)]+)\)", body):
            if int(m.group(1)) >= 20:
                print(f"    wide trigger ({m.group(1)} words): {m.group(2).strip()[:120]}")
        break

print("\n=== 3. INSPECT TOP UNTOUCHED HOT SIGNALS ===", flush=True)
for label, pat in [
    ("gen_gm[*].col", "gen_gm__BRA__0__KET____DOT__col"),
    ("gen_pool[*].lsel", "gen_pool__BRA__0__KET____DOT__lsel"),
    ("sel_nrec.acc", "sel_nrec__DOT__acc"),
    ("gen_upd[*].lf1", "gen_upd__BRA__0__KET____DOT__lf1"),
    ("i_bank.cnt_q", "i_bank__DOT__cnt_q"),
    ("i_issue_read_operands.rd_list", "i_issue_read_operands__DOT__rd_list"),
    ("gen_vio_bank.i_cam__ent_i", "i_cam__ent_i"),
    ("u_recover.t1_faval_s", "u_recover__DOT__t1_faval_s"),
]:
    files = find_tu(pat)
    print(f"\n  --- {label}: {len(files)} TUs (first={Path(files[0]).name if files else 'NONE'}) ---", flush=True)
    if files:
        txt = Path(files[0]).read_text(errors="replace")
        i = txt.find(pat)
        # print 12 lines around first occurrence
        ls = txt[max(0, i-120):i+900].splitlines()
        for l in ls[:12]:
            print("   ", l[:150])
