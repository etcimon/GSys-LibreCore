#!/usr/bin/env python3
"""Deep fault-data inspection for remaining Q2, Q3 (r131 0x100014), Q4 (2 asserts), Q12/N6 (3 hangs)."""
import sqlite3

db = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory = sqlite3.Row

def run_q(title, sql):
    print(f'\n=== {title} ===')
    for r in db.execute(sql).fetchall():
        print(' | '.join(str(r[k]) for k in r.keys()))

run_q('Q4 FULL ASSERT RAW', """
SELECT r.tag, e.cycle, e.etype, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='assert'
ORDER BY r.id, e.cycle
""")

run_q('Q3 r131 0x100014 RVFI & EVENTS around 5570552', """
SELECT 'event' AS src, e.cycle, e.etype, e.pc, e.addr, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE r.tag='hyp8-osbi-scalar-r131' AND e.cycle BETWEEN 5569000 AND 5572000
ORDER BY e.cycle LIMIT 20
""")

run_q('Q3 r131 RVFI around 5570552', """
SELECT v.cycle, v.priv, v.pc, v.insn, v.rd, v.rd_val, v.mem_addr, v.mem_val
FROM rvfi v JOIN run r ON r.id=v.run_id
WHERE r.tag='hyp8-osbi-scalar-r131' AND v.cycle BETWEEN 5570000 AND 5571000
ORDER BY v.cycle LIMIT 20
""")

run_q('Q12/N6 FULL HANG RAW (mc-casack2-l2hot, mc-casack2-l3, cycprog13 800133da)', """
SELECT r.tag, r.test, e.cycle, e.etype, e.pc, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='hang'
  AND ((r.tag IN ('mc-casack2-l2hot-t1','mc-casack2-l3-t1') AND e.etype='hang.fu3.op0')
       OR (r.tag='hyp8-witness-cycprog13' AND e.pc='00000000800133da'))
ORDER BY r.id, e.cycle LIMIT 12
""")
