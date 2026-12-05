#!/usr/bin/env python3
import re, subprocess
from collections import Counter
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
SRC_OVL = M / "hyp8-packed-tiled"
SRC_MUX = Path("/tmp/clkskip-work/mux-ab/src")

print("=== 1. PERF REPORT CYCLES:U TOP 40 ===", flush=True)
rep = Path("/tmp/clkskip-work/perf_cand/report.txt").read_text(errors="replace")
idx = rep.find("event 'cycles:u'")
if idx != -1:
    print("\n".join(rep[idx:].splitlines()[:55]), flush=True)

print("\n=== 2. INSPECT TOP HOT GENERATED FUNCTIONS ===", flush=True)
targets = [
    "__nba_sequent__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__147",
    "__nba_sequent__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__528",
    "__nba_sequent__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__435",
    "__nba_comb__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__1177",
    "__nba_comb__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__1150",
    "__nba_comb__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__660",
    "__nba_comb__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__262",
    "__act_comb__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__541",
    "__act_comb__TOP__g6lc_testharness__i_cluster__gen_core__BRA__0__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc__359",
]

# Locate files containing each target via grep -l
for t in targets:
    p = subprocess.run(["grep", "-rl", t, str(SRC_MUX), str(SRC_OVL), str(M)],
                       capture_output=True, text=True)
    files = [x for x in p.stdout.splitlines() if x.endswith(".cpp")]
    # Prefer mux > ovl > M
    chosen = files[0] if files else None
    if not chosen:
        print(f"\n--- {t}: NOT FOUND ---")
        continue
    txt = Path(chosen).read_text(errors="replace")
    m = re.search(r"void [^\n]*" + re.escape(t) + r"\([^\n]*\)\s*\{", txt)
    if not m:
        continue
    # Find end of function
    start = m.start()
    end = txt.find("\n}\n", start)
    body = txt[start:end+3] if end != -1 else txt[start:start+4000]
    lines = body.splitlines()
    # Count LHS destinations
    lhs = Counter()
    for ln in lines:
        lm = re.match(r"\s+vlSelf->([\w_]+)", ln)
        if lm:
            lhs[lm.group(1)] += 1
    print(f"\n--- {t.split('__')[-2]}__{t.split('__')[-1]} ({Path(chosen).name}, {len(lines)} lines, {len(body)} B) ---")
    print("  top LHS:", lhs.most_common(6))
    for ln in lines[:18]:
        print("   ", ln[:150])
