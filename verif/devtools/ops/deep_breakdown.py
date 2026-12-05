#!/usr/bin/env python3
import re, subprocess
from collections import Counter, defaultdict
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
SRC_OVL = M / "hyp8-packed-tiled"
SRC_MUX = Path("/tmp/clkskip-work/mux-ab/src")

p = subprocess.run(
    ["perf", "report", "-i", "/tmp/clkskip-work/perf_cand/perf.data",
     "--stdio", "--no-children", "--sort=symbol", "--percent-limit=0.01"],
    capture_output=True, text=True
)
sections = p.stdout.split("# Samples:")
insns_rows, cyc_map = [], {}
for sec in sections[1:]:
    m_ev = re.search(r"of event '([^']+)'", sec)
    if not m_ev: continue
    for ln in sec.splitlines():
        m = re.match(r"^\s*([0-9.]+)%\s+\[.\]\s+(\S+)", ln)
        if not m: continue
        pct, sym = float(m.group(1)), m.group(2).split("(")[0]
        if m_ev.group(1) == "instructions:u": insns_rows.append((pct, sym))
        else: cyc_map[sym] = pct

func_to_file = {}
for root_dir in (SRC_MUX, SRC_OVL, M):
    if not root_dir.is_dir(): continue
    g = subprocess.run(
        ["grep", "-rn", "-E", r"^(VL_INLINE_OPT )?void Vg6lc_testharness_.*\{$",
         str(root_dir), "--include=*DepSet*.cpp"],
        capture_output=True, text=True
    )
    for ln in g.stdout.splitlines():
        parts = ln.split(":", 2)
        if len(parts) < 3: continue
        fm = re.search(r"void\s+([\w]+)\(", parts[2])
        if fm and fm.group(1) not in func_to_file:
            func_to_file[fm.group(1)] = (parts[0], int(parts[1]))

fcache = {}
def glines(fp):
    if fp not in fcache: fcache[fp] = Path(fp).read_text(errors="replace").splitlines()
    return fcache[fp]

by_sig_insns, by_sig_cyc, by_sig_cnt = Counter(), Counter(), Counter()
sig_samples = {}

for pct, fname in insns_rows:
    if "___024root" in fname: continue
    info = func_to_file.get(fname)
    if not info: continue
    fpath, lno = info
    lines = glines(fpath)
    body = []
    for x in lines[lno-1:]:
        body.append(x)
        if x == "}": break
    # Find first real statement after // Body
    bi = 0
    for idx, x in enumerate(body):
        if "// Body" in x:
            bi = idx + 1
            break
    # Collect LHS targets (skip vlSymsp and comments)
    dests = Counter()
    first_stmt = []
    for x in body[bi:]:
        if len(first_stmt) < 22:
            first_stmt.append(x)
        dm = re.match(r"\s+vlSelf->(?:__PVT__)?([\w]+)", x)
        if dm and dm.group(1) != "vlSymsp":
            sig = re.sub(r"__BRA__\d+__KET__", "[*]", dm.group(1))
            pts = sig.split("__DOT__")
            short = ".".join(pts[-2:]) if len(pts) >= 2 else sig
            dests[short] += 1
    if not dests: continue
    top = dests.most_common(1)[0][0]
    btxt = "\n".join(body[bi:])
    has_cat = (btxt.count("<< 0x3fU") + btxt.count("<< 0x3eU")) >= 2
    has_tern = btxt.count(" ? ") >= 30
    tag = "BITCAT" if has_cat else ("TERN" if has_tern else "OTHER")
    key = f"{tag}:{top}"
    by_sig_insns[key] += pct
    by_sig_cyc[key] += cyc_map.get(fname, 0.0)
    by_sig_cnt[key] += 1
    if key not in sig_samples:
        sig_samples[key] = (fname.split("__")[-1], Path(fpath).name, len(body), first_stmt)

print("=== TOP 35 HOT SIGNALS BY PATTERN:MODULE.SIGNAL (covering all >=0.01% core funcs) ===", flush=True)
tot_i = tot_c = 0.0
for k, v in by_sig_insns.most_common(35):
    c = by_sig_cyc[k]
    tot_i += v; tot_c += c
    print(f"  {v:5.2f}% insn | {c:5.2f}% cyc | {by_sig_cnt[k]:3d} fn | {k}")
print(f"  TOP 35 SUBTOTAL: {tot_i:.2f}% insns | {tot_c:.2f}% cycles", flush=True)

print("\n=== DETAILED SAMPLES FOR TOP 10 BITCAT & TOP 6 TERN ===", flush=True)
shown = {"BITCAT": 0, "TERN": 0}
for k, v in by_sig_insns.most_common(45):
    t = k.split(":")[0]
    if t not in shown or shown[t] >= (8 if t == "BITCAT" else 5):
        continue
    shown[t] += 1
    fnum, fn, nl, snip = sig_samples[k]
    print(f"\n--- {k} ({v:.2f}% insn, {by_sig_cyc[k]:.2f}% cyc, {by_sig_cnt[k]} fn, ex=__{fnum} {nl} ln in {fn}) ---")
    for s in snip[:14]:
        print("  ", s[:160])

SM = Path("/opt/testharness/runs/hyp8-sleep-clkskip-t1/output/model")
vb = SM / "Variane_testharness"
print(f"\n=== SLEEP-CLKSKIP: binary={vb.is_file()} size={vb.stat().st_size if vb.is_file() else 0} ===", flush=True)
