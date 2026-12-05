#!/usr/bin/env python3
import re, subprocess, sys
from collections import Counter
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
SRC_OVL = M / "hyp8-packed-tiled"
SRC_MUX = Path("/tmp/clkskip-work/mux-ab/src")
SM = Path("/opt/testharness/runs/hyp8-sleep-clkskip-t1/output/model")

print("=== 1. SLEEP-CLKSKIP BINARY + WHAT GOT DEFERRED ===", flush=True)
vb = SM / "Variane_testharness"
print(f"  binary={vb.is_file()} size={vb.stat().st_size if vb.is_file() else 0} objs={len(list(SM.glob('*.o')))}", flush=True)
for p in sorted(SM.glob("*___024root__DepSet_*.cpp")):
    txt = p.read_text(errors="replace")
    if "clkskip_sink" in txt:
        print(f"  {p.name}:")
        for m in re.finditer(r"void [^\n]*clkskip_sink_refresh__[^\n]*\{.*?\n\}", txt, re.S):
            body = m.group(0)
            calls = re.findall(r"Vg6lc_testharness_\w+\(", body)
            print(f"    {body.splitlines()[0]} -> {len(calls)} calls: {calls[:4]}")

# Check triggers of core 1 _nba_comb__ calls in SM
print("\n=== 2. SLEEP-CLKSKIP: SAMPLE CORE 1 _nba_comb__ GUARDS IN __Vthread__nba ===", flush=True)
g_guards = Counter()
for p in sorted(SM.glob("*___024root__DepSet_*.cpp")):
    txt = p.read_text(errors="replace")
    if "__Vthread__nba__" not in txt:
        continue
    lines = txt.splitlines()
    for idx, ln in enumerate(lines):
        if "gen_core__BRA__1__KET__" in ln and "___nba_comb__" in ln:
            ctx = " | ".join(x.strip() for x in lines[max(0, idx-3):idx] if "if (" in x or "wordAny" in x or "at(" in x)
            g_guards[ctx] += 1
for k, v in g_guards.most_common(10):
    print(f"  {v:4d}x  {k[:140]}")

# 3. Scan ALL non-u_recover core TUs for wide bit-by-bit patterns (64-bit << 0x3fU | << 0x3eU ...)
print("\n=== 3. SCAN ALL CORE TUs FOR BIT-PACK / TRANSPOSE / MUX PATTERNS ===", flush=True)
p = subprocess.run(
    ["perf", "report", "-i", "/tmp/clkskip-work/perf_cand/perf.data",
     "--stdio", "--no-children", "--sort=symbol", "--percent-limit=0.01"],
    capture_output=True, text=True
)
sections = p.stdout.split("# Samples:")
insns_rows, cyc_map = [], {}
for sec in sections[1:]:
    m_ev = re.search(r"of event '([^']+)'", sec)
    if not m_ev:
        continue
    for ln in sec.splitlines():
        m = re.match(r"^\s*([0-9.]+)%\s+\[.\]\s+(\S+)", ln)
        if not m:
            continue
        pct, sym = float(m.group(1)), m.group(2).split("(")[0]
        if m_ev.group(1) == "instructions:u":
            insns_rows.append((pct, sym))
        else:
            cyc_map[sym] = pct

# Index ALL function definitions in M/OVL/MUX
func_to_file = {}
for root_dir in (SRC_MUX, SRC_OVL, M):
    if not root_dir.is_dir():
        continue
    g = subprocess.run(
        ["grep", "-rn", "-E", r"^(VL_INLINE_OPT )?void Vg6lc_testharness_.*\{$",
         str(root_dir), "--include=*DepSet*.cpp"],
        capture_output=True, text=True
    )
    for ln in g.stdout.splitlines():
        parts = ln.split(":", 2)
        if len(parts) < 3:
            continue
        fm = re.search(r"void\s+([\w]+)\(", parts[2])
        if fm and fm.group(1) not in func_to_file:
            func_to_file[fm.group(1)] = (parts[0], int(parts[1]))

# Classify EVERY hot core function >=0.01% by structural C++ pattern!
pat_insns, pat_cyc, pat_cnt = Counter(), Counter(), Counter()
mod_insns, mod_cyc = Counter(), Counter()
fcache = {}
def glines(fp):
    if fp not in fcache:
        fcache[fp] = Path(fp).read_text(errors="replace").splitlines()
    return fcache[fp]

for pct, fname in insns_rows:
    cpct = cyc_map.get(fname, 0.0)
    info = func_to_file.get(fname)
    if not info:
        continue
    fpath, lno = info
    if "___024root" in fname:
        continue
    lines = glines(fpath)
    body = []
    for x in lines[lno-1:]:
        body.append(x)
        if x == "}":
            break
    btxt = "\n".join(body)
    # Classify dominant C++ idiom
    n_bitshift64 = btxt.count("<< 0x3fU") + btxt.count("<< 0x3eU")
    n_ternary = btxt.count(" ? ")
    n_vlwide = btxt.count("VL_SHIFTL_W") + btxt.count("VL_SHIFTR_W") + btxt.count("VL_AND_W") + btxt.count("VL_OR_W")
    n_tile = btxt.count("g6lc_column::")
    n_packed = btxt.count("(0U - ((")
    n_constpool = btxt.count("__ConstPool__")
    # Extract module name from first vlSelf-> write
    mm = re.search(r"vlSelf->(?:__PVT__)?([\w]+)", btxt[120:])
    mod = "other"
    if mm:
        sig = re.sub(r"__BRA__\d+__KET__", "[*]", mm.group(1))
        pts = sig.split("__DOT__")
        mod = ".".join(pts[-2:]) if len(pts) >= 2 else sig
    mod_insns[mod] += pct
    mod_cyc[mod] += cpct

    if n_bitshift64 >= 4 and ("__mem_col" in btxt or "__age_col" in btxt or btxt.count("1U &") >= 20):
        pat = "bit_concat_transpose_or_gather"
    elif n_bitshift64 >= 2:
        pat = "bit_concat_64_other"
    elif n_tile > 0:
        pat = "already_tiled"
    elif n_packed > 0:
        pat = "already_packed_rows_or_mux"
    elif n_ternary >= 50:
        pat = "wide_ternary_mux_tree"
    elif n_vlwide >= 10:
        pat = "vlwide_helper_calls"
    elif n_constpool >= 20:
        pat = "constpool_masked_copy"
    else:
        pat = "scalar_or_mixed_logic"
    pat_insns[pat] += pct
    pat_cyc[pat] += cpct
    pat_cnt[pat] += 1

print(f"  Covered {sum(pat_insns.values()):.2f}% insns, {sum(pat_cyc.values()):.2f}% cycles across {sum(pat_cnt.values())} core funcs:")
for k, v in pat_insns.most_common():
    print(f"  {k:34s} {v:6.2f}% insn | {pat_cyc[k]:6.2f}% cyc | {pat_cnt[k]:4d} funcs")

print("\n=== 4. TOP 30 RTL MODULE.SIGNAL ACROSS ALL HOT FUNCS (>=0.01%) ===", flush=True)
for k, v in mod_insns.most_common(30):
    print(f"  {v:6.2f}% insn | {mod_cyc[k]:6.2f}% cyc | {k}")
