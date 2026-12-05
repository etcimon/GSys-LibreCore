#!/usr/bin/env python3
"""11 brand-new fault-data-driven SQL pattern-seeking queries (N1..N11)."""
import sqlite3

db = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory = sqlite3.Row

def run_q(title, sql, max_rows=18):
    print(f'\n==================== {title} ====================')
    try:
        cur = db.execute(sql)
        cols = [d[0] for d in cur.description]
        rows = cur.fetchall()
        print(' | '.join(cols))
        print('-' * min(115, sum(len(c) + 3 for c in cols)))
        for r in rows[:max_rows]:
            print(' | '.join((str(r[c]) if r[c] is not None else '')[:135] for c in cols))
        if len(rows) > max_rows:
            print(f'... ({len(rows)} total rows)')
    except Exception as e:
        print(f'ERROR: {e}')

# N1: RVFI largest single-instruction commit cycle gaps & unaligned mem_addr
run_q('N1: RVFI largest single-step commit cycle gaps per (run,core,hart)', """
WITH g AS (
  SELECT run_id, core, hart, cycle, pc, insn, mem_addr,
         cycle - LAG(cycle) OVER (PARTITION BY run_id, core, hart ORDER BY cycle, rowid) AS dcyc
  FROM rvfi
)
SELECT r.tag, r.test, g.core, g.hart, g.cycle, g.dcyc, g.pc, g.insn, g.mem_addr
FROM g JOIN run r ON r.id=g.run_id
WHERE g.dcyc >= 200 AND g.dcyc < 500000
ORDER BY g.dcyc DESC LIMIT 18
""")

# N2: RVFI anomalous mem_addr (unaligned or null/low or non-DRAM/non-MMIO)
run_q('N2: RVFI low/null/unusual mem_addr accesses', """
SELECT r.tag, r.test, v.priv, substr(v.mem_addr, 1, 10) AS addr_hi, COUNT(*) AS n,
       MIN(v.mem_addr) AS a0, MAX(v.mem_addr) AS a1, MIN(v.pc) AS pc0
FROM rvfi v JOIN run r ON r.id=v.run_id
WHERE v.mem_addr IS NOT NULL AND v.mem_addr != '' AND v.mem_addr != '0000000000000000'
  AND substr(v.mem_addr, 1, 9) NOT IN ('000000008', '000000001', '000000000', 'ffffffff8')
GROUP BY r.tag, r.test, v.priv, addr_hi
ORDER BY n DESC LIMIT 18
""")

# N3: PTW errors where PTE != 0 (v=1 permission/reserved/A/D/superpage faults!)
run_q('N3: PTW errors with NON-ZERO PTE (v=1 / reserved / A/D / misaligned superpage)', """
SELECT r.tag, e.etype, e.addr, COUNT(*) AS n, MIN(e.cycle) AS c0, substr(MIN(e.raw), 1, 135) AS sample
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='ptw' AND e.raw NOT LIKE '%pte=0000000000000000%'
GROUP BY r.tag, e.etype, e.addr
ORDER BY n DESC LIMIT 18
""")

# N4: tlb.? and rare TLB events
run_q('N4: tlb.? and non-LU TLB events', """
SELECT r.tag, e.etype, COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1,
       substr(MIN(e.raw), 1, 135) AS sample
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='tlb' AND e.etype != 'tlb.LU'
GROUP BY r.tag, e.etype
ORDER BY n DESC LIMIT 18
""")

# N5: wbuf non-plain drops or tx_single violations
run_q('N5: wbuf anomalies (non-plain or viol!=0)', """
SELECT r.tag, e.etype, e.cycle, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='wbuf'
  AND (e.raw NOT LIKE '%dropped=plain%' OR (e.raw LIKE '%viol=%' AND e.raw NOT LIKE '%viol=0%'))
LIMIT 18
""")

# N6: Non-idle hangs with lsu_ready=0 or flush_if=1 or flush_ex=1
run_q('N6: Hang events with lsu_ready=0 or flush_if=1 or flush_ex=1', """
SELECT r.tag, r.test, e.etype, e.pc, COUNT(*) AS n, MIN(e.cycle) AS c0,
       substr(MIN(e.raw), 1, 135) AS sample
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='hang'
  AND (e.raw LIKE '%lsu_ready=0%' OR e.raw LIKE '%flush_if=1%' OR e.raw LIKE '%flush_ex=1%')
GROUP BY r.tag, e.etype, e.pc
ORDER BY n DESC LIMIT 18
""")

# N7: Highest flush_cyc per retired instruction across all runs
run_q('N7: Highest flush_cyc / ret ratio across runs (ret >= 1000)', """
SELECT r.tag, r.test, c.cycle, c.ret, c.flush_cyc, c.lu_replay, c.mem_viol,
       ROUND(1.0 * c.flush_cyc / MAX(1, c.ret), 3) AS flush_per_ret
FROM census c JOIN run r ON r.id=c.run_id
WHERE c.ret >= 1000 AND c.flush_cyc > 100
GROUP BY r.id
HAVING c.cycle = MAX(c.cycle)
ORDER BY flush_per_ret DESC LIMIT 18
""")

# N8: Census rows with non-zero wbuf_full / mshr_full / rtab_full / dmiss
run_q('N8: Census wbuf_full / mshr_full / rtab_full / dmiss non-zero scan', """
SELECT r.tag, r.test, MAX(c.cycle) AS max_cyc,
       MAX(CASE WHEN c.detail LIKE '%wbuf_full=%' AND c.detail NOT LIKE '%wbuf_full=0 %' THEN 1 ELSE 0 END) AS has_wbf,
       MAX(CASE WHEN c.detail LIKE '%mshr_full=%' AND c.detail NOT LIKE '%mshr_full=0 %' THEN 1 ELSE 0 END) AS has_mf,
       MAX(CASE WHEN c.detail LIKE '%rtab_full=%' AND c.detail NOT LIKE '%rtab_full=0 %' THEN 1 ELSE 0 END) AS has_rf,
       substr(MAX(c.detail), 1, 135) AS sample_mem
FROM census c JOIN run r ON r.id=c.run_id
WHERE c.detail LIKE '%wbuf_full=%'
  AND (c.detail NOT LIKE '%wbuf_full=0 %' OR c.detail NOT LIKE '%mshr_full=0 %' OR c.detail NOT LIKE '%rtab_full=0 %')
GROUP BY r.id
ORDER BY r.id DESC LIMIT 18
""")

# N9: pc_sample unexpected privilege/region combinations
run_q('N9: pc_sample unexpected priv/region combinations', """
SELECT r.tag, p.priv, p.region, COUNT(*) AS n, MIN(p.pc) AS pc0, MAX(p.pc) AS pc1
FROM pc_sample p JOIN run r ON r.id=p.run_id
WHERE (p.priv=0 AND p.region != 'user')
   OR (p.priv=1 AND p.region IN ('rom', 'firmware'))
   OR (p.priv=3 AND p.region IN ('kernel', 'user'))
   OR p.region NOT IN ('rom', 'firmware', 'kernel', 'user')
GROUP BY r.tag, p.priv, p.region
ORDER BY n DESC LIMIT 18
""")

# N10: kv equiv keys with unexpected/non-trivial counters
run_q('N10: kv equiv interesting non-zero / rare checks', """
SELECT r.tag, r.test, k.key, k.value
FROM kv k JOIN run r ON r.id=k.run_id
WHERE k.section='equiv'
  AND (k.key LIKE '%refusals%' OR k.key LIKE '%head-only%' OR k.key LIKE '%pubmarks%'
       OR k.key LIKE '%ras_upd%' OR k.key LIKE '%grpgo%')
  AND CAST(k.value AS INTEGER) > 0
ORDER BY CAST(k.value AS INTEGER) DESC LIMIT 18
""")

# N11: Live witnesses & recent non-pass runs (id >= 640)
run_q('N11: Recent runs (id >= 660) & live witness progress', """
SELECT r.id, r.tag, r.test, r.verdict, r.last_cycle, r.log_bytes, r.ingested_utc,
       (SELECT COUNT(*) FROM uart u WHERE u.run_id=r.id) AS n_uart,
       (SELECT COUNT(*) FROM event e WHERE e.run_id=r.id AND e.class='hang') AS n_hang
FROM run r
WHERE r.id >= 660
ORDER BY r.id DESC LIMIT 20
""")
