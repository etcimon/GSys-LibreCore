#!/usr/bin/env python3
import re, sqlite3
from collections import Counter
from pathlib import Path

print("=== 1. CAND.DB TOP 35 NON-STL HOT FUNCS ===", flush=True)
db = sqlite3.connect("/tmp/clkskip-work/mux-ab/cand.db")
rows = db.execute(
    "SELECT insn_count, size, n_jcc, n_simd512, name FROM functions "
    "WHERE tier='HOT' AND name NOT LIKE '%stl%' ORDER BY insn_count DESC LIMIT 35"
).fetchall()
for i, s, j, simd, n in rows:
    print(f"  {i:7d} insns  {s:7d} B  jcc={j:5d} zmm={simd:4d}  {n}")
print(flush=True)

print("=== 2. CAND.DB HOT BY MODULE/PATTERN (non-stl) ===", flush=True)
all_hot = db.execute(
    "SELECT insn_count, size, name FROM functions WHERE tier='HOT' AND name NOT LIKE '%stl%'"
).fetchall()
by_cls, by_cls_b = Counter(), Counter()
for i, s, n in all_hot:
    if "__Vthread__nba" in n:
        k = "Vthread_nba"
    elif "g6lc_core" in n:
        m = re.search(r"___([a-z_]+)__", n)
        k = "g6lc_core:" + (m.group(1) if m else "other")
    elif "testharness" in n or "root" in n:
        m = re.search(r"___([a-z_]+)__", n)
        k = "root:" + (m.group(1) if m else "other")
    else:
        k = "other:" + n[:40]
    by_cls[k] += i
    by_cls_b[k] += s
for k, i in by_cls.most_common(20):
    print(f"  {k:32s} {i:10d} insns  {by_cls_b[k]/1048576:6.2f} MB")
print(flush=True)

print("=== 3. SLEEP-CLKSKIP STATUS ===", flush=True)
sm = Path("/opt/testharness/runs/hyp8-sleep-clkskip-t1/output/model")
vbin = sm / "Variane_testharness"
print("  binary exists:", vbin.is_file(), vbin.stat().st_size if vbin.is_file() else 0, flush=True)
print("  .o count:", len(list(sm.glob("*.o"))), " / .cpp count:", len(list(sm.glob("*.cpp"))), flush=True)
