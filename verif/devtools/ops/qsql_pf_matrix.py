import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py

TAGS = sys.argv[1].split(',') if len(sys.argv) > 1 else [
    'mc-directed-wfifo-t1', 'mc-directed-l3pf4-t1',
    'mc-directed-l3pf4xpg-t1', 'mc-directed-l3pf4xpgq-t1'
]
code = r'''
import sqlite3, sys
tags = sys.argv[1].split(',')
db = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory = sqlite3.Row
keys = ['cycles','l2_hit','l2_miss','l3_hit','l3_miss',
        'l3_pf_issue','l3_pf_useful','l3_pf_drop','l3_pf_cand','l3_pf_wait',
        'l3_pf_noport','l3_pf_probebusy','l3_pf_dtag','l3_pf_dinflt','l3_pf_dwtrk',
        'l3_pf_dway','l3_pf_dmshr','aw_fire','ar_fire','hub_aw_hold_other',
        'wbusy','inv_adm','mem_nready','rr_loss','wqfull','sigwait']
for tag in tags:
    rows = list(db.execute('select id,tag,test,verdict,last_cycle from run where tag=? order by test,id', (tag,)))
    print('\nTAG', tag, 'runs', len(rows))
    for r in rows:
        print('RID', r['id'], r['test'], r['verdict'], 'last', r['last_cycle'])
        vals = {}
        for k in keys:
            row = db.execute('select value from kv where run_id=? and key=?', (r['id'], k)).fetchone()
            if row: vals[k] = row[0]
        print('KV', ' '.join(f'{k}={v}' for k,v in vals.items()))
        cen = db.execute('select cycle,detail from census where run_id=? and hart=0 order by cycle desc limit 1', (r['id'],)).fetchone()
        if cen:
            detail = cen['detail']
            interesting = []
            for part in detail.split():
                if any(part.startswith(p) for p in ('ret=', 'ld=', 'st=', 'alu=', 'br=', 'empty=', 'notissued=', 'inflight=', 'held=')):
                    interesting.append(part)
            print('CEN', cen['cycle'], ' '.join(interesting[:24]))
print('\nDONE')
'''
# qsql_helper sends code through a remote python stdin path; pass tags by embedding safely.
code = code.replace('sys.argv[1]', repr(','.join(TAGS)))
run_remote_py(code, 100)
