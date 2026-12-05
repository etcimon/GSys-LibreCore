#!/usr/bin/env python3
import json, re, subprocess
from collections import Counter
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
SM = Path("/opt/testharness/runs/hyp8-sleep-clkskip-t1/output/model")

print("=== 1. HOST CPUS & SLEEP-CLKSKIP BINARY ===", flush=True)
print("  nproc:", subprocess.check_output(["nproc"], text=True).strip())
vb = SM / "Variane_testharness"
print(f"  sleep-clkskip binary={vb.is_file()} size={vb.stat().st_size if vb.is_file() else 0}")
for p in sorted(SM.glob("Vg6lc_testharness__verFiles.dat")):
    m = re.search(r'^C "(.*)"$', p.read_text(), re.M)
    if m: print("  sleep vlt cmd:", m.group(1)[:300])
for p in sorted(M.glob("Vg6lc_testharness__verFiles.dat")):
    m = re.search(r'^C "(.*)"$', p.read_text(), re.M)
    if m: print("  mc    vlt cmd:", m.group(1)[:300])

print("\n=== 2. CHECK --assert / VL_DEBUG / PGO / OPT IN MC BUILD ===", flush=True)
bl = (M / "build.log").read_text(errors="replace")
for ln in bl.splitlines():
    if "g++" in ln and "DepSet" in ln:
        print("  compile line:", ln[:240])
        break

print("\n=== 3. WHY DID -fclock-skip-sink DEFER ONLY 13 CALLS ON SLEEP MODEL? ===", flush=True)
# Check what triggers exist in ___eval_triggers__act in SM
for p in sorted(SM.glob("*___024root__DepSet_*.cpp")):
    txt = p.read_text(errors="replace")
    if "___eval_triggers__act(" in txt and "{" in txt:
        idx = txt.find("___eval_triggers__act(")
        sub = txt[idx:idx+40000]
        # Print trigger bits 0x448..0x460 and any 0x15c, 0x180, 0x20d, 0x24a
        for ln in sub.splitlines():
            if any(tok in ln for tok in ("0x44", "0x45", "0x15c", "0x180", "0x20d", "0x24a", "0x14d", "core_clk")):
                print("  trig:", ln.strip()[:140])
        break

print("\n=== 4. INSPECT mem_col, age_col, vio_age_d, unres_e, unnamedblk12.ou TU COUNTS ===", flush=True)
for label, pat in [
    ("mem_col", "i_sb_commit_bundle__DOT__mem_col\\["),
    ("age_col", "i_vio_red__DOT__age_col\\["),
    ("ooo_age_older", "__Vfunc_ooo_age_older__"),
    ("t1_alloc_older", "i_release__DOT__t1_alloc_older\\["),
    ("same_rd_as_rs", "same_rd_as_rs"),
    ("dwait_d", "i_stl_red__DOT__dwait_d"),
    ("rob_d", "i_rob__DOT__rob_d\\["),
    ("mem_n", "i_sb_lifecycle__DOT__mem_n\\["),
    ("VL_STOP_MT", "VL_STOP_MT"),
]:
    g = subprocess.run(["grep", "-rl", "-E", pat, str(M), "--include=*g6lc_core*DepSet*.cpp"],
                       capture_output=True, text=True)
    tus = g.stdout.splitlines()
    print(f"  {label:18s}: {len(tus):4d} core TUs")

print("\n=== 5. EXACT STRUCTURE OF mem_col[0x1f0U] ===", flush=True)
f377 = M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp"
if f377.is_file():
    lines = f377.read_text(errors="replace").splitlines()
    # Print first 45 lines of body
    for i, ln in enumerate(lines):
        if "mem_col[0x1f0U]" in ln:
            print("\n".join("  " + x[:140] for x in lines[i:i+30]))
            break
    # Count how many mem_col[...] assignments in this TU
    mc_assigns = re.findall(r"mem_col\[(0x[0-9a-f]+|\d+)U\]\s*=", "\n".join(lines))
    print(f"  __377.cpp has {len(mc_assigns)} mem_col assigns, indices: {mc_assigns[:12]} ... {mc_assigns[-4:]}")

print("\n=== 6. MTASK SCHEDULE STRUCTURE IN MC MODEL (__Vthread__nba__0/1) ===", flush=True)
for p in sorted(M.glob("*___024root__DepSet_*.cpp")):
    txt = p.read_text(errors="replace")
    for tid in (0, 1):
        hdr = f"____Vthread__nba__{tid}("
        if hdr in txt and "{" in txt:
            idx = txt.find(hdr)
            end = txt.find("\n}\n", idx)
            body = txt[idx:end]
            mtasks = re.findall(r"Verilated::mtaskId\((\d+)\)", body)
            # For each mtask, count core 0/1/2/3 calls
            chunks = re.split(r"Verilated::mtaskId\((\d+)\)", body)
            print(f"  Lane {tid}: {len(mtasks)} mtasks: {mtasks}")
            for j in range(1, len(chunks), 2):
                mid = chunks[j]
                cbody = chunks[j+1]
                cores = [cbody.count(f"gen_core__BRA__{c}__KET__") for c in range(4)]
                waits = len(re.findall(r"spinUntil", cbody))
                print(f"    mtask {int(mid):2d}: core_calls={cores} waits={waits} lines={cbody.count(chr(10))}")
