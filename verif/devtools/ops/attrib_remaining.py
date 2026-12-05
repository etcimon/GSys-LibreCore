#!/usr/bin/env python3
import re, subprocess
from collections import Counter
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
SRC_OVL = M / "hyp8-packed-tiled"
SRC_MUX = Path("/tmp/clkskip-work/mux-ab/src")

p = subprocess.run(
    ["perf", "report", "-i", "/tmp/clkskip-work/perf_cand/perf.data",
     "--stdio", "--no-children", "--sort=symbol", "--percent-limit=0.02"],
    capture_output=True, text=True
)
sections = p.stdout.split("# Samples:")
events = {}
for sec in sections[1:]:
    m_ev = re.search(r"of event '([^']+)'", sec)
    if not m_ev:
        continue
    rows = []
    for ln in sec.splitlines():
        m = re.match(r"^\s*([0-9.]+)%\s+\[.\]\s+(\S+)", ln)
        if m:
            rows.append((float(m.group(1)), m.group(2)))
    events[m_ev.group(1)] = rows

# Map definitions ONLY (lines ending with '{', not ';')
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
        fpath, lno, decl = parts
        fm = re.search(r"void\s+([\w]+)\(", decl)
        if fm and fm.group(1) not in func_to_file:
            func_to_file[fm.group(1)] = (fpath, int(lno))

print(f"Indexed {len(func_to_file)} function definitions", flush=True)

cyc_map = {sym.split("(")[0]: pct for pct, sym in events.get("cycles:u", [])}
lhs_insns, lhs_cyc, lhs_cnt = Counter(), Counter(), Counter()
file_cache = {}
details = []

def get_lines(fp):
    if fp not in file_cache:
        file_cache[fp] = Path(fp).read_text(errors="replace").splitlines()
    return file_cache[fp]

for pct, sym in events.get("instructions:u", [])[:250]:
    fname = sym.split("(")[0]
    info = func_to_file.get(fname)
    if not info:
        continue
    fpath, lno = info
    lines = get_lines(fpath)
    body = []
    for x in lines[lno-1:]:
        body.append(x)
        if x == "}":
            break
    dests = Counter()
    for x in body:
        dm = re.match(r"\s+(?:vlSelf->|__V|VL_)([\w_]+)", x)
        if dm:
            sig = dm.group(1)
            if sig == "vlSymsp":
                continue
            sig = sig.removeprefix("__PVT__")
            sig_norm = re.sub(r"__BRA__\d+__KET__", "[*]", sig)
            parts = sig_norm.split("__DOT__")
            short = ".".join(parts[-2:]) if len(parts) >= 2 else sig_norm
            dests[short] += 1
    top_dest = dests.most_common(1)[0][0] if dests else "other"
    kind = ("nba_seq" if "___nba_sequent__" in fname else
            "nba_cmb" if "___nba_comb__" in fname else
            "act_cmb" if "___act_comb__" in fname else
            "act_seq" if "___act_sequent__" in fname else "sched")
    key = f"{kind}:{top_dest}"
    lhs_insns[key] += pct
    lhs_cyc[key] += cyc_map.get(fname, 0.0)
    lhs_cnt[key] += 1
    if len(details) < 30 and kind != "sched":
        details.append((pct, cyc_map.get(fname, 0.0), kind, fname.split("__")[-1],
                        len(body), top_dest, Path(fpath).name, body[4:16]))

print("\n=== TOP 30 DYNAMIC HOT DESTINATIONS (top 250 funcs, grouped by kind:module.signal) ===", flush=True)
for k, v in lhs_insns.most_common(30):
    print(f"  {v:6.2f}% insn | {lhs_cyc[k]:6.2f}% cyc | {lhs_cnt[k]:3d} funcs | {k}")

print("\n=== SNIPPETS OF TOP 10 DISTINCT DESTINATIONS ===", flush=True)
seen = set()
for pct, cpct, kind, num, nlines, td, fn, snip in details:
    k = f"{kind}:{td}"
    if k in seen:
        continue
    seen.add(k)
    print(f"\n--- {k} (__{num}, {pct:.2f}% insn, {cpct:.2f}% cyc, {nlines} lines, {fn}) ---")
    for s in snip[:10]:
        print("  ", s[:155])
    if len(seen) >= 12:
        break

sm = Path("/opt/testharness/runs/hyp8-sleep-clkskip-t1/output/model")
vb = sm / "Variane_testharness"
print(f"\n=== SLEEP-CLKSKIP: binary={vb.is_file()} size={vb.stat().st_size if vb.is_file() else 0} objs={len(list(sm.glob('*.o')))} ===", flush=True)
