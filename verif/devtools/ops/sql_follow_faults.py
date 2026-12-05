#!/usr/bin/env python3
"""Follow-up fault-data SQL queries on Q2 (IFE priv1 user-VA storm), Q3 (xbar), Q5 (RVFI anomalies), Q7 (ldbuf_full)."""
import sqlite3

db = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory = sqlite3.Row

def run_q(title, sql, max_rows=20):
    print(f'\n=== {title} ===')
    cur = db.execute(sql)
    cols = [d[0] for d in cur.description]
    rows = cur.fetchall()
    print(' | '.join(cols))
    for r in rows[:max_rows]:
        print(' | '.join((str(r[c]) if r[c] is not None else '')[:140] for c in cols))

run_q('Q2-detail: IFE priv1.cause12 burst at 1509824600 & 3f85023470', """
SELECT e.cycle, e.etype, e.addr, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE r.tag='hyp8-osbi-scalar-r127m' AND e.class='ife'
  AND (e.cycle BETWEEN 1509824500 AND 1509824900 OR e.addr='0000003f85023470')
ORDER BY e.cycle LIMIT 20
""")

run_q('Q2-causes: ALL IFE etypes across DB', """
SELECT e.etype, COUNT(*) AS n, COUNT(DISTINCT e.addr) AS dist_va, substr(MIN(e.raw), 1, 140) AS sample
FROM event e WHERE e.class='ife'
GROUP BY e.etype ORDER BY n DESC
""")

run_q('Q3-xbar: ALL stall.xbar & axi.r.hole raw rows', """
SELECT r.tag, r.test, e.cycle, e.etype, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.etype LIKE 'stall.xbar%' OR e.etype='axi.r.hole'
ORDER BY r.id DESC, e.cycle LIMIT 20
""")

run_q('Q5-rvfi-faults: RVFI anomalies (x0 non-zero write, odd PC, non-canonical PC)', """
SELECT r.tag, r.test,
       SUM(CASE WHEN v.rd=0 AND v.rd_val IS NOT NULL AND v.rd_val != '0000000000000000' AND v.rd_val != '0' THEN 1 ELSE 0 END) AS x0_nz,
       SUM(CASE WHEN v.pc IS NOT NULL AND substr(v.pc, -1) IN ('1','3','5','7','9','b','d','f','B','D','F') THEN 1 ELSE 0 END) AS odd_pc,
       SUM(CASE WHEN v.pc = '0000000000000000' THEN 1 ELSE 0 END) AS zero_pc,
       COUNT(*) AS tot
FROM rvfi v JOIN run r ON r.id=v.run_id
GROUP BY r.id
HAVING x0_nz > 0 OR odd_pc > 0 OR zero_pc > 0
LIMIT 20
""")

run_q('Q7-uart-1430m: UART around ldbuf_full peak 1428M-1434M & 574M', """
SELECT u.cycle, u.ktime, u.text
FROM uart u JOIN run r ON r.id=u.run_id
WHERE r.tag='hyp8-osbi-scalar-r127m'
  AND ((u.cycle BETWEEN 565000000 AND 585000000) OR (u.cycle BETWEEN 1420000000 AND 1445000000))
ORDER BY u.cycle LIMIT 20
""")
