#!/usr/bin/env python3
import re, subprocess
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
SM = Path("/opt/testharness/runs/hyp8-sleep-clkskip-t1/output/model")
SG = Path("/opt/testharness/runs/hyp8-sleepgatefix-aggregate-t1/output/model")

print("=== 1. SLEEP MODELS READY? ===", flush=True)
for name, d in [("sleep-clkskip", SM), ("sleepgatefix", SG), ("mc-csrfix", M)]:
    b = d / "Variane_testharness"
    print(f"  {name:15s}: exists={b.is_file()} size={b.stat().st_size if b.is_file() else 0}")

print("\n=== 2. FIND EXACT BIT STRIDE OF mem_col AND age_col ===", flush=True)
def show_assign(fpath, pat, max_lines=40):
    txt = Path(fpath).read_text(errors="replace")
    m = re.search(pat, txt)
    if not m:
        print(f"  {pat} not found in {fpath}")
        return
    end = txt.find(";", m.start())
    stmt = txt[m.start():end+1]
    # Extract all (word_idx, shift) pairs
    reads = re.findall(r"\[((?:0x[0-9a-fA-F]+|\d+))U\](?:\s*>>\s*((?:0x[0-9a-fA-F]+|\d+))U)?", stmt)
    bits = [int(w, 0)*32 + (int(s, 0) if s else 0) for w, s in reads[1:]]
    diffs = [bits[i+1] - bits[i] for i in range(min(10, len(bits)-1))]
    print(f"  {Path(fpath).name} {stmt.splitlines()[0].strip()[:90]}")
    print(f"    total reads={len(bits)} first8_bits={bits[:8]} diffs={diffs}")

show_assign(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp", r"mem_col\[0x1f0U\]\s*=")
show_assign(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp", r"mem_col\[0x1f1U\]\s*=")
show_assign(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp", r"mem_col\[0x1f2U\]\s*=")
show_assign(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__782.cpp", r"age_col\[0x16U\]\s*=")
show_assign(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__782.cpp", r"age_col\[0x17U\]\s*=")

print("\n=== 3. EXACT STRUCTURE OF ooo_age_older IN vio_age_d, gen_unres_e, unnamedblk12.ou ===", flush=True)
for label, fp, nlines in [
    ("vio_age_d", M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__418.cpp", 35),
    ("gen_unres_e", M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__492.cpp", 35),
    ("unnamedblk12.ou", M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__436.cpp", 35),
    ("same_rd_as_rs", M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__855.cpp", 28),
    ("dwait_d", M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__554.cpp", 28),
]:
    lines = fp.read_text(errors="replace").splitlines()
    bi = next((i+1 for i, l in enumerate(lines) if "// Body" in l), 0)
    print(f"\n  --- {label} ({fp.name}) ---")
    for l in lines[bi:bi+nlines]:
        print("   ", l[:155])

print("\n=== 4. CHECK CORE 1 _nba_comb__ CALLS IN SLEEP-CLKSKIP ===", flush=True)
# Find what trigger bits are in word 5 (0x100c0000ULL) and word 0x11 (0x30800ULL)
# word 5 bits: 5*64 + bit; word 0x11 bits: 17*64 + bit = 1088 + bit = 0x440 + bit
# 0x30800 = bit 11 (0x44b = clk_i), bit 16 (0x450 = core_clk[1]?), bit 17 (0x451 = core_clk[1]?)
# 0x100c0000 = bit 18 (0x152), bit 19 (0x153), bit 28 (0x15c)
for p in sorted(SM.glob("*___024root__DepSet_*.cpp")):
    txt = p.read_text(errors="replace")
    if "___eval_triggers__act(" in txt and "{" in txt:
        idx = txt.find("___eval_triggers__act(")
        end = txt.find("\n}\n", idx)
        body = txt[idx:end]
        for bit_hex in ("0x152U", "0x153U", "0x15cU", "0x44bU", "0x44eU", "0x44fU", "0x450U", "0x451U", "0x452U", "0x453U", "0x454U", "0x455U"):
            m = re.search(r"this->__VactTriggered\.at\(" + bit_hex + r"\)\s*=\s*[^;]+;", body)
            if not m:
                m = re.search(r"vlSelf->__VactTriggered\.at\(" + bit_hex + r"\)\s*=\s*[^;]+;", body)
            if m:
                print(f"  {bit_hex}: {m.group(0).replace(chr(10), ' ')[:150]}")
        break
