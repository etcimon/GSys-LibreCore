#!/usr/bin/env python3
"""Attribute the remaining 103.8B instructions & 170B cycles of sentinel-ab (736.8 cyc/s)."""
import re, subprocess
from collections import Counter
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
SRC_SENT = Path("/tmp/clkskip-work/sentinel-ab/src")
SRC_OVL = M / "hyp8-packed-tiled"

p = subprocess.run(
    ["perf", "report", "-i", "/tmp/clkskip-work/perf_sent/perf.data",
     "--stdio", "--no-children", "--sort=symbol", "--percent-limit=0.02"],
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

# Category breakdown
for ev_name, rows in [("instructions:u", insns_rows), ("cycles:u", [(v, k) for k, v in cyc_map.items()])]:
    cat = Counter()
    for pct, sym in rows:
        if "spinUntil" in sym: k = "spinUntil"
        elif "workerLoop" in sym: k = "workerLoop"
        elif "__Vthread__nba" in sym: k = "Vthread_nba"
        elif "eval_triggers" in sym or "memcmp" in sym: k = "triggers+memcmp"
        elif "memmove" in sym or "memcpy" in sym or "memset" in sym: k = "memmove/cpy"
        elif "___nba_sequent__" in sym: k = "nba_sequent"
        elif "___nba_comb__" in sym: k = "nba_comb"
        elif "___act_comb__" in sym: k = "act_comb"
        elif "___act_sequent__" in sym: k = "act_sequent"
        elif "___eval_" in sym: k = "eval_dispatch"
        else: k = "other"
        cat[k] += pct
    print(f"=== {ev_name} (covered {sum(cat.values()):.1f}%) ===", flush=True)
    for k, v in cat.most_common():
        print(f"  {k:20s} {v:6.2f}%")

# Index definitions (prefer sentinel-ab/src > ovl > M)
func_to_file = {}
for root_dir in (SRC_SENT, SRC_OVL, M):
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

by_sig_i, by_sig_c, by_sig_n = Counter(), Counter(), Counter()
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
    bi = next((i+1 for i, x in enumerate(body) if "// Body" in x), 0)
    dests = Counter()
    for x in body[bi:]:
        dm = re.match(r"\s+vlSelf->(?:__PVT__)?([\w]+)", x)
        if dm and dm.group(1) != "vlSymsp":
            sig = re.sub(r"__BRA__\d+__KET__", "[*]", dm.group(1))
            pts = sig.split("__DOT__")
            dests[".".join(pts[-2:]) if len(pts) >= 2 else sig] += 1
    if not dests: continue
    top = dests.most_common(1)[0][0]
    in_sent = "SENT" if str(SRC_SENT) in fpath else "ORIG"
    key = f"{in_sent}:{top}"
    by_sig_i[key] += pct
    by_sig_c[key] += cyc_map.get(fname, 0.0)
    by_sig_n[key] += 1

print("\n=== TOP 30 REMAINING HOT SIGNALS IN 736.8 cyc/s MODEL ===", flush=True)
for k, v in by_sig_i.most_common(30):
    print(f"  {v:5.2f}% insn | {by_sig_c[k]:5.2f}% cyc | {by_sig_n[k]:3d} fn | {k}")
