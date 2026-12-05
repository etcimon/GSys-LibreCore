import sqlite3

db = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')

def n0(v):
    return 0 if v is None else v

print('=== P1: MATCHED 2M-CYCLE COMPARISON: 704 (CURRENT 234d719fb) vs 703/702/700 ===')
for rid in (704, 703, 702, 700):
    rows = db.execute('''
        SELECT r.id, r.tag, c.cycle, c.hart, c.ret, c.ipc,
               c.flush_cyc, c.lu_replay, c.mem_viol, c.ldbuf_full, c.detail
        FROM census c JOIN run r ON r.id = c.run_id
        WHERE r.id=? AND c.cycle=2000000 AND c.hart=0
        ORDER BY c.ret DESC LIMIT 1
    ''', (rid,)).fetchall()
    for x in rows:
        print(f'  run={x[0]} {x[1]:28s} cyc={x[2]} ret={n0(x[4]):7d} ipc={float(x[5] or 0):.3f} flush={n0(x[6]):4d} lur={n0(x[7]):5d} mv={n0(x[8]):5d} ldbf={n0(x[9]):4d}')
        print(f'    detail: {(x[10] or "")[:180]}')

print('\n=== P2: RUN 704 LATEST FRONTIER (ALL ROWS) ===')
for x in db.execute('''
    SELECT cycle, hart, ret, ipc, flush_cyc, lu_replay, mem_viol, ldbuf_full, detail
    FROM census WHERE run_id=704 ORDER BY cycle DESC, ret DESC LIMIT 12
'''):
    print(f'  cyc={x[0]:8d} h={x[1]} ret={n0(x[2]):7d} ipc={float(x[3] or 0):.3f} flush={n0(x[4]):4d} lur={n0(x[5]):4d} mv={n0(x[6]):4d} | {(x[8] or "")[:130]}')

print('\n=== P3: EVENTS IN RUNS 704, 703, 702, 700 ===')
for r in db.execute('''
    SELECT r.id, r.tag, e.etype, COUNT(*) AS n, MIN(e.cycle), MAX(e.cycle)
    FROM event e JOIN run r ON r.id = e.run_id
    WHERE r.id IN (704, 703, 702, 700)
    GROUP BY r.id, e.etype
    ORDER BY r.id DESC, n DESC
    LIMIT 40
'''):
    print(' ', r)

print('\n=== P4: RUN 704 UART & KV ===')
for u in db.execute('SELECT line_no, cycle, text FROM uart WHERE run_id=704 ORDER BY line_no ASC LIMIT 25'):
    print('  UART:', u)
for k in db.execute('SELECT section, key, value FROM kv WHERE run_id=704 ORDER BY section, key LIMIT 40'):
    print('  KV:', k)
