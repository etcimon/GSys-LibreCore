#!/usr/bin/env python3
"""Deep forensic analysis of sentinel-r3 (1,218 cyc/s):
1. Inspect the 2,198 triggers in ___eval_triggers__act
2. Check exact consumers of u_recover, same_rd_as_rs, rd_list, gen_gm.col, mem_col
3. Accurate fixed-point assert-only dead-cone analysis (tracking local temps & dead-only ifs)
4. Inspect i_bank.e_q / gen_upd.lf1 / wk_h3 / gen_pool.lsel for SIMD / empty-bank gating!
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

print("=== 1. WHAT ARE THE 2,198 TRIGGERS IN ___eval_triggers__act? ===", flush=True)
for n in all_tus:
    if "___024root" not in n: continue
    txt = tu_path(n).read_text(errors="replace")
    if "___eval_triggers__act(" in txt and "{" in txt:
        idx = txt.find("___eval_triggers__act(")
        end = txt.find("\n}\n", idx)
        body = txt[idx:end]
        trigs = re.findall(r"__VactTriggered\.at\([^)]+\)\s*=\s*[^;]+;", body)
        sig_cats = Counter()
        for t in trigs:
            # Extract signal suffix
            ms = re.findall(r"__DOT__([\w]+)", t)
            s = ms[-1] if ms else "top"
            if "Vtrigrprev" in t:
                sig_cats["Vtrigrprev:" + s] += 1
            else:
                sig_cats["other:" + s] += 1
        print(f"  total={len(trigs)}, top 25 trigger signals:", flush=True)
        for k, v in sig_cats.most_common(25):
            print(f"    {v:4d}x  {k}")
        print("  sample trigger lines:", flush=True)
        for t in trigs[:5]:
            print("   ", re.sub(r"\s+", " ", t)[:150])
        break

print("\n=== 2. WHO READS same_rd_as_rs, rd_list, u_recover.t1_faval_s, mem_col? ===", flush=True)
core_tus = [n for n in all_tus if "g6lc_core" in n and "__Slow" not in n]
for sig in ("same_rd_as_rs", "i_issue_read_operands__DOT__rd_list",
            "u_recover__DOT__t1_faval_s", "u_recover__DOT__t1_aval_s",
            "i_sb_commit_bundle__DOT__mem_col"):
    readers = Counter()
    for n in core_tus:
        txt = tu_path(n).read_text(errors="replace")
        if sig not in txt: continue
        for m in re.finditer(r"(?:^|\n)[ \t]+([^;\n]*vlSelf->\w*" + re.escape(sig) + r"[^;]*);", txt):
            stmt = m.group(1)
            # Check if sig is on RHS (not LHS)
            eq = stmt.find("=")
            if eq != -1 and sig in stmt[eq+1:]:
                lhs = re.search(r"vlSelf->(?:__PVT__)?(\w+)", stmt[:eq])
                if lhs:
                    s = re.sub(r"__BRA__\d+__KET__", "[*]", lhs.group(1))
                    pts = s.split("__DOT__")
                    readers[".".join(pts[-2:]) if len(pts) >= 2 else s] += 1
                else:
                    readers["local_or_ctrl"] += 1
    print(f"  {sig}: readers={readers.most_common(6)}", flush=True)

print("\n=== 3. CHECK IF i_issue_read_operands IS DEAD OR GATED IN FULL OOO ===", flush=True)
# Check how many vars match i_issue_read_operands in g6lc_core__pi37.h and where its outputs go
hdr = (M / "Vg6lc_testharness_g6lc_core__pi37.h").read_text()
iro_vars = re.findall(r"/\*[^*]*\*/\s+(\w*i_issue_read_operands\w*);", hdr)
print(f"  i_issue_read_operands member vars: {len(iro_vars)}")
iro_outs = [v for v in iro_vars if "__Vcellout__" in v]
print(f"  __Vcellout__ of i_issue_read_operands ({len(iro_outs)}): {iro_outs[:10]}")

print("\n=== 4. INSPECT TOP 3 IQ BANK FUNCTIONS (i_bank.e_q / gen_upd.lf1 / i_bank.wk_h3) ===", flush=True)
for label, pat in [
    ("i_bank.e_q (__446)", "i_g6lc__446("),
    ("i_bank.e_q (__163)", "i_g6lc__163("),
    ("gen_gm.col", "gen_gm__BRA__0__KET____DOT__col"),
]:
    g = subprocess.run(["grep", "-rl", pat, str(M), "--include=*g6lc_core*DepSet*.cpp"],
                       capture_output=True, text=True)
    fs = g.stdout.splitlines()
    print(f"\n  --- {label}: {len(fs)} files ({Path(fs[0]).name if fs else 'NONE'}) ---", flush=True)
    if fs:
        txt = Path(fs[0]).read_text(errors="replace")
        i = txt.find(pat)
        lines = txt[i:i+2200].splitlines()
        for l in lines[:22]:
            print("   ", l[:155])
