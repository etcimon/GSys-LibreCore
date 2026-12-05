#!/usr/bin/env python3
"""Profile sentinel-r3 (1,218 cyc/s, 94.56B insns, 108.56B cycles) and attribute
every remaining hotspot by category, module.signal, C++ idiom, and TU."""
import re, subprocess
from collections import Counter
from pathlib import Path

R3 = Path("/tmp/clkskip-work/sentinel-r3")
R2 = Path("/tmp/clkskip-work/sentinel-r2")
M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
ELF = Path("/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf")
OUT = Path("/tmp/clkskip-work/perf_r3")
OUT.mkdir(parents=True, exist_ok=True)

# 1. Record perf on sentinel-r3 +verilator+noassert
subprocess.run(
    ["taskset", "-c", "2,4", "perf", "record", "-e", "instructions:u,cycles:u",
     "-F", "1999", "-o", str(OUT / "perf.data"), "--",
     str(R3 / "Variane_testharness"), "+verilator+noassert",
     "+tohost_addr=0x80001000", "+debug_disable", "+max-cycles=200000", str(ELF)],
    cwd=str(OUT), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
)

p = subprocess.run(
    ["perf", "report", "-i", str(OUT / "perf.data"),
     "--stdio", "--no-children", "--sort=symbol", "--percent-limit=0.02"],
    capture_output=True, text=True, check=True,
)
(OUT / "report.txt").write_text(p.stdout)

sections = p.stdout.split("# Samples:")
insns_rows, cyc_rows, cyc_map = [], [], {}
for sec in sections[1:]:
    m_ev = re.search(r"of event '([^']+)'", sec)
    if not m_ev: continue
    ev = m_ev.group(1)
    for ln in sec.splitlines():
        m = re.match(r"^\s*([0-9.]+)%\s+\[.\]\s+(\S+)", ln)
        if not m: continue
        pct, sym = float(m.group(1)), m.group(2).split("(")[0]
        if ev == "instructions:u": insns_rows.append((pct, sym))
        else:
            cyc_rows.append((pct, sym))
            cyc_map[sym] = pct

# 2. Category breakdown
for ev_name, rows in [("instructions:u", insns_rows), ("cycles:u", cyc_rows)]:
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
        elif "htif" in sym or "fesvr" in sym or "write" in sym or "fprintf" in sym or "vfprintf" in sym or "printf" in sym: k = "tb/rvfi_io"
        else: k = "other"
        cat[k] += pct
    print(f"=== {ev_name} (covered {sum(cat.values()):.1f}% across {len(rows)} funcs) ===", flush=True)
    for k, v in cat.most_common():
        print(f"  {k:20s} {v:6.2f}%")

# 3. Top 20 raw symbols by cycles:u
print("\n=== TOP 20 SYMBOLS BY cycles:u ===", flush=True)
for pct, sym in cyc_rows[:20]:
    print(f"  {pct:5.2f}% cyc | {sym[-110:]}")

# 4. Index definitions across R3 -> R2 -> OVL -> M
func_to_file = {}
for root_dir in (R3 / "src", R2 / "src", M / "hyp8-packed-tiled", M):
    if not root_dir.is_dir(): continue
    g = subprocess.run(
        ["grep", "-rn", "-E", r"^(VL_INLINE_OPT )?void Vg6lc_testharness_.*\{$",
         str(root_dir), "--include=*DepSet*.cpp"],
        capture_output=True, text=True,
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

by_subsys_i, by_subsys_c = Counter(), Counter()
by_sig_i, by_sig_c, by_sig_n = Counter(), Counter(), Counter()
for pct, fname in insns_rows:
    cpct = cyc_map.get(fname, 0.0)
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
    subsys = Counter()
    for x in body[bi:]:
        dm = re.match(r"\s+vlSelf->(?:__PVT__)?([\w]+)", x)
        if dm and dm.group(1) != "vlSymsp":
            sig = re.sub(r"__BRA__\d+__KET__", "[*]", dm.group(1))
            pts = sig.split("__DOT__")
            dests[".".join(pts[-2:]) if len(pts) >= 2 else sig] += 1
            # Classify subsystem
            if "i_iq" in sig: ss = "ooo_iq"
            elif "i_lsq" in sig: ss = "ooo_lsq"
            elif "i_rob" in sig: ss = "ooo_rob"
            elif "i_rename" in sig: ss = "ooo_rename"
            elif "i_scoreboard" in sig: ss = "scoreboard"
            elif "i_issue_read_operands" in sig: ss = "issue_read_op"
            elif "ex_stage_i" in sig: ss = "ex_stage"
            elif "i_cache_subsystem" in sig or "wt_" in sig: ss = "l1_cache"
            elif "csr_regfile" in sig: ss = "csr"
            elif "id_stage" in sig or "frontend" in sig: ss = "frontend_id"
            elif "i_noc" in sig or "l2" in sig or "l3" in sig or "xbar" in sig: ss = "uncore_l2_l3"
            else: ss = "other_core"
            subsys[ss] += 1
    if not dests: continue
    top = dests.most_common(1)[0][0]
    top_ss = subsys.most_common(1)[0][0]
    by_subsys_i[top_ss] += pct
    by_subsys_c[top_ss] += cpct
    by_sig_i[top] += pct
    by_sig_c[top] += cpct
    by_sig_n[top] += 1

print("\n=== BY RTL SUBSYSTEM (core funcs >=0.02%) ===", flush=True)
for k, v in by_subsys_i.most_common():
    print(f"  {k:20s} {v:6.2f}% insn | {by_subsys_c[k]:6.2f}% cyc")

print("\n=== TOP 35 SIGNALS IN 1,218 cyc/s MODEL ===", flush=True)
for k, v in by_sig_i.most_common(35):
    print(f"  {v:5.2f}% insn | {by_sig_c[k]:5.2f}% cyc | {by_sig_n[k]:3d} fn | {k}")
