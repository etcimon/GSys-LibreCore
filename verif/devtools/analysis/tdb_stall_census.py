#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Parse tracedb census.detail [stall-census] lines into a compact per-window
stall-attribution table (empty/notissued/inflight/held + WT dcache mem counters).

Usage: tdb_stall_census.py [run_id]
"""
import os
import re
import sqlite3
import sys

DB = os.environ.get("HYP8_TRACEDB", "/opt/testharness/tracedb/hyp8-trace.sqlite")
RID = int(sys.argv[1]) if len(sys.argv) > 1 else int(os.environ.get("RID", "13653"))


def parse(detail: str) -> dict:
    d = {}
    if not detail:
        return d
    for k in ("ret", "ack_cyc", "ack_full"):
        m = re.search(rf"\b{k}=(\d+)", detail)
        d[k] = int(m.group(1)) if m else None
    m = re.search(r"ipc=([\d.]+)", detail)
    d["ipc"] = float(m.group(1)) if m else None
    m = re.search(r"empty=(\d+) \(flush (\d+)\)", detail)
    if m:
        d["empty"], d["empty_flush"] = int(m.group(1)), int(m.group(2))
    m = re.search(r"retired ld=(\d+) st=(\d+) alu=(\d+) br=(\d+) mul=(\d+) csr=(\d+)", detail)
    if m:
        d["ret_ld"], d["ret_st"], d["ret_alu"], d["ret_br"] = map(int, m.groups()[:4])
    for tag in ("notissued", "inflight"):
        m = re.search(tag + r" ld=(\d+) st=(\d+) alu=(\d+) br=(\d+) mul=(\d+) csr=(\d+) fpu=(\d+) oth=(\d+)", detail)
        if m:
            d[tag] = sum(map(int, m.groups()))
    m = re.search(r"held st_sb=(\d+) ex=(\d+) csr=(\d+) halt=(\d+) oth=(\d+)", detail)
    if m:
        d["held"] = sum(map(int, m.groups()))
    for k in ("dmiss", "dc_req", "dc_gnt", "mshr_full", "rtab_full", "wbuf_full"):
        m = re.search(rf"\b{k}=(\d+)", detail)
        d[k] = int(m.group(1)) if m else None
    m = re.search(r"mshr_occ\{[^}]*\}=\{([^}]*)\}", detail)
    if m:
        d["mshr_occ"] = m.group(1)
    return d


def main() -> int:
    db = sqlite3.connect(f"file:{DB}?mode=ro", uri=True)
    db.execute("PRAGMA query_only=ON")
    rows = db.execute(
        "SELECT cycle, ret, ipc, flush_cyc, lu_replay, mem_viol, ldbuf_full, detail "
        "FROM census WHERE run_id=? ORDER BY cycle", (RID,)
    ).fetchall()
    print(f"run_id={RID} rows={len(rows)}")
    if not rows:
        return 1
    parsed = [(r[0], parse(r[7]), r[1:7]) for r in rows]
    max_cyc = parsed[-1][0]
    targets = {
        "q1": max_cyc // 4,
        "mid": max_cyc // 2,
        "q3": (3 * max_cyc) // 4,
        "final": max_cyc,
    }
    print("\nwindow            cyc        ret        ipc    empty%  notiss%  inflight%  held   ldbufF  luRep  memViol  flushCyc")
    for name, t in targets.items():
        cyc, p, counters = min(parsed, key=lambda x: abs(x[0] - t))
        ret, ipc, fc, lr, mv, lb = counters
        def pct(c):
            return f"{100*c/cyc:.1f}%" if (c is not None and cyc) else "  -  "
        print(f"{name:16} {cyc:>11,} {ret or 0:>10,} {ipc or 0:>6.3f}  "
              f"{pct(p.get('empty')):>6} {pct(p.get('notissued')):>7} {pct(p.get('inflight')):>9}  "
              f"{pct(p.get('held')):>5}  {lb or 0:>7,} {lr or 0:>6,} {mv or 0:>7,} {fc or 0:>8,}")
        if p.get("mshr_occ") or p.get("wbuf_full") is not None:
            print("     mshr_occ=", p.get("mshr_occ"), " mshr_full=", p.get("mshr_full"),
                  " wbuf_full=", p.get("wbuf_full"), " rtab_full=", p.get("rtab_full"), " dmiss=", p.get("dmiss"))
    return 0


if __name__ == "__main__":
    sys.exit(main())
