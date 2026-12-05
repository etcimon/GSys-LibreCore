#!/usr/bin/env python3
"""Run 12 novel fault-driven SQL pattern-seeking queries on /opt/testharness/tracedb/hyp8-trace.sqlite."""
import sqlite3

DB = '/opt/testharness/tracedb/hyp8-trace.sqlite'
db = sqlite3.connect(DB)
db.row_factory = sqlite3.Row

def run_q(title, sql, max_rows=20):
    print(f'\n==================== {title} ====================')
    try:
        cur = db.execute(sql)
        cols = [d[0] for d in cur.description]
        rows = cur.fetchall()
        print(' | '.join(cols))
        print('-' * min(120, sum(len(c) + 3 for c in cols)))
        for r in rows[:max_rows]:
            vals = [str(r[c]) if r[c] is not None else '' for c in cols]
            print(' | '.join(v[:130] for v in vals))
        if len(rows) > max_rows:
            print(f'... ({len(rows)} total rows)')
    except Exception as e:
        print(f'ERROR: {e}')

# Q1: PTW repeat/storm VAs (non-phys-alias)
run_q('Q1: PTW non-alias fault VA storms', """
SELECT r.tag, e.etype, e.addr, COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1,
       substr(MIN(e.raw), 1, 130) AS sample
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='ptw' AND e.etype NOT LIKE '%phys-alias%'
GROUP BY r.tag, e.etype, e.addr
ORDER BY n DESC LIMIT 20
""")

# Q2: Instruction fetch exceptions (IFE) by etype/addr/cause
run_q('Q2: IFE faults by etype & top VAs', """
SELECT r.tag, e.etype, e.addr, COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1,
       substr(MIN(e.raw), 1, 130) AS sample
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='ife'
GROUP BY r.tag, e.etype, e.addr
ORDER BY n DESC LIMIT 20
""")

# Q3: XBAR / AXI / L2 / L3 non-final stall & bus anomalies
run_q('Q3: XBAR / AXI / L2 / L3 live stall & bus faults', """
SELECT r.tag, e.etype, e.aux, COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1,
       substr(MIN(e.raw), 1, 140) AS sample
FROM event e JOIN run r ON r.id=e.run_id
WHERE (e.class='axi' AND e.etype != 'axi.r.untagged')
   OR (e.class='stall' AND (e.aux IS NULL OR e.aux != 'final'))
GROUP BY r.tag, e.etype, e.aux
ORDER BY n DESC LIMIT 20
""")

# Q4: All assertions across the entire DB
run_q('Q4: Every assertion event in DB', """
SELECT r.tag, r.test, e.cycle, e.etype, e.raw
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.class='assert'
ORDER BY r.id DESC, e.cycle
""")

# Q5: RVFI table schema & fault/anomaly summary
print('\n==================== Q5: RVFI schema & anomalies ====================')
cols = [r[1] for r in db.execute('PRAGMA table_info(rvfi)').fetchall()]
print('rvfi cols:', cols)
rcnt = db.execute('SELECT COUNT(*) FROM rvfi').fetchone()[0]
print('rvfi total rows:', rcnt)
if rcnt > 0:
    run_q('Q5b: RVFI per-run summary', """
    SELECT r.tag, r.test, COUNT(*) AS n, MIN(v.cycle) AS c0, MAX(v.cycle) AS c1
    FROM rvfi v JOIN run r ON r.id=v.run_id
    GROUP BY r.id ORDER BY n DESC LIMIT 15
    """)

# Q6: IPC collapse windows in r127m (non-idle, cycle < 1.5B)
run_q('Q6: r127m lowest-IPC 2M-cycle active boot windows (<1.5B)', """
WITH s AS (
  SELECT cycle, ret, flush_cyc, mem_viol, ldbuf_full,
         LAG(cycle) OVER (ORDER BY cycle) AS pcyc,
         LAG(ret) OVER (ORDER BY cycle) AS pret,
         LAG(flush_cyc) OVER (ORDER BY cycle) AS pflush,
         LAG(mem_viol) OVER (ORDER BY cycle) AS pviol,
         LAG(ldbuf_full) OVER (ORDER BY cycle) AS pldbf
  FROM census c JOIN run r ON r.id=c.run_id
  WHERE r.tag='hyp8-osbi-scalar-r127m' AND c.hart=0 AND c.kind='periodic'
    AND c.ret IS NOT NULL AND c.cycle <= 1500000000
)
SELECT cycle, (cycle-pcyc) AS dcyc, (ret-pret) AS dret,
       ROUND(1.0*(ret-pret)/MAX(1,cycle-pcyc), 4) AS dipc,
       (flush_cyc-pflush) AS dflush, (mem_viol-pviol) AS dviol, (ldbuf_full-pldbf) AS dldbf
FROM s
WHERE pcyc IS NOT NULL AND (cycle-pcyc) > 0
ORDER BY dipc ASC LIMIT 20
""")

# Q7: ldbuf_full & mem_viol burst windows in r127m
run_q('Q7: r127m highest ldbuf_full / mem_viol burst windows', """
WITH m AS (
  SELECT cycle, flush_cyc, lu_replay, mem_viol, ldbuf_full,
         LAG(cycle) OVER (ORDER BY cycle) AS pcyc,
         LAG(flush_cyc) OVER (ORDER BY cycle) AS pflush,
         LAG(lu_replay) OVER (ORDER BY cycle) AS prepl,
         LAG(mem_viol) OVER (ORDER BY cycle) AS pviol,
         LAG(ldbuf_full) OVER (ORDER BY cycle) AS pldbf
  FROM census c JOIN run r ON r.id=c.run_id
  WHERE r.tag='hyp8-osbi-scalar-r127m' AND c.ldbuf_full IS NOT NULL
)
SELECT cycle, (cycle-pcyc) AS dcyc, (ldbuf_full-pldbf) AS dldbf,
       (mem_viol-pviol) AS dviol, (lu_replay-prepl) AS drepl, (flush_cyc-pflush) AS dflush
FROM m
WHERE pcyc IS NOT NULL AND (cycle-pcyc) > 0
ORDER BY dldbf DESC LIMIT 20
""")

# Q8: High-density temporal fault bursts (>=5 events of same etype within 200 cycles)
run_q('Q8: High-density temporal event storms (same etype, 200-cyc bucket)', """
SELECT r.tag, e.etype, (e.cycle / 200) * 200 AS cyc_win, COUNT(*) AS burst_n,
       MIN(e.addr) AS addr0, MAX(e.addr) AS addr1
FROM event e JOIN run r ON r.id=e.run_id
WHERE e.etype NOT IN ('tlb.LU', 'axi.r.untagged', 'wbuf.drop', 'idle.halted', 'idle.wfi')
GROUP BY r.id, e.etype, cyc_win
HAVING burst_n >= 8
ORDER BY burst_n DESC LIMIT 20
""")

# Q9: Thread progress asymmetry / non-WFI max_gap outliers across MC runs
run_q('Q9: Thread non-WFI max_gap outliers (>10k cycles, wfi=0)', """
SELECT r.tag, r.test, t.core, t.hart, t.retired, ROUND(t.ipc,3) AS ipc, t.max_gap, t.wfi
FROM thread t JOIN run r ON r.id=t.run_id
WHERE t.max_gap >= 10000 AND (t.wfi IS NULL OR t.wfi = 0)
ORDER BY t.max_gap DESC LIMIT 20
""")

# Q10: Extreme L2/Hub backpressure ratios (mem_nready, rr_loss, l2_hold_r1, hub_ar_hold)
run_q('Q10: Extreme L2/Hub backpressure & stall ratios', """
SELECT r.tag, r.test,
       MAX(CASE WHEN k.key='aw_fire' THEN CAST(k.value AS INTEGER) END) AS aw,
       MAX(CASE WHEN k.key='ar_fire' THEN CAST(k.value AS INTEGER) END) AS ar,
       MAX(CASE WHEN k.key='mem_nready' THEN CAST(k.value AS INTEGER) END) AS mem_nr,
       MAX(CASE WHEN k.key='rr_loss' THEN CAST(k.value AS INTEGER) END) AS rr_loss,
       MAX(CASE WHEN k.key='hub_ar_hold' THEN CAST(k.value AS INTEGER) END) AS ar_hold,
       MAX(CASE WHEN k.key='hub_aw_hold_slot' THEN CAST(k.value AS INTEGER) END) AS aw_slot,
       MAX(CASE WHEN k.key='l2_hold_r1' THEN CAST(k.value AS INTEGER) END) AS l2_r1,
       MAX(CASE WHEN k.key='l2_hold_r2' THEN CAST(k.value AS INTEGER) END) AS l2_r2
FROM kv k JOIN run r ON r.id=k.run_id
WHERE k.section IN ('mc_cache', 'mc_hub')
GROUP BY r.id
HAVING mem_nr > 100 OR rr_loss > 5 OR ar_hold > 5 OR aw_slot > 0 OR l2_r1 > 5
ORDER BY mem_nr DESC, rr_loss DESC LIMIT 20
""")

# Q11: Faulty/warning/error UART console lines across ALL runs
run_q('Q11: Faulty/error/warning UART messages across all runs', """
SELECT r.tag, u.cycle, u.ktime, u.text
FROM uart u JOIN run r ON r.id=u.run_id
WHERE lower(u.text) LIKE '%bug%' OR lower(u.text) LIKE '%oops%'
   OR lower(u.text) LIKE '%panic%' OR lower(u.text) LIKE '%fail%'
   OR lower(u.text) LIKE '%error%' OR lower(u.text) LIKE '%unaligned%'
   OR lower(u.text) LIKE '%stall%' OR lower(u.text) LIKE '%timeout%'
   OR lower(u.text) LIKE '%lockup%' OR lower(u.text) LIKE '%corrupt%'
ORDER BY r.id DESC, u.line_no LIMIT 25
""")

# Q12: Non-RC4 elevated since_ack hang clusters (>=5000 cycles, excluding 0x8000a014)
run_q('Q12: Non-RC4 elevated since_ack hang clusters (>=5000 cyc)', """
SELECT r.tag, r.test, e.etype, e.pc, ea.bucket, ea.evidence,
       COUNT(*) AS n, MIN(e.cycle) AS c0, MAX(e.cycle) AS c1,
       MAX(ea.since_ack) AS max_ack, substr(MIN(e.raw), 1, 120) AS sample
FROM event e
JOIN event_analysis ea ON ea.event_id=e.id
JOIN run r ON r.id=e.run_id
WHERE e.class='hang' AND ea.since_ack >= 5000
  AND (e.pc IS NULL OR e.pc != '000000008000a014')
GROUP BY r.tag, e.etype, e.pc, ea.bucket, ea.evidence
ORDER BY max_ack DESC LIMIT 20
""")
