import sys
sys.path.insert(0, '.devin-tmp')
from qsql_helper import run_remote_py
rids = sys.argv[1] if len(sys.argv) > 1 else '499,719,725'
code = f'''
import sqlite3
db = sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
db.row_factory = sqlite3.Row
print('SCHEMA', [r[1] for r in db.execute('pragma table_info(census)')])
for rid in [{rids}]:
    print('\\nRID', rid)
    rows = list(db.execute('select cycle,hart,ret,detail from census where run_id=? and hart=0 order by cycle', (rid,)))
    print('rows', len(rows))
    for r in rows:
        detail = r['detail'] or ''
        # Preserve the compact raw detail; consumers can parse the repeated groups offline.
        print('C', r['cycle'], 'ret', r['ret'], detail[:260])
'''
run_remote_py(code, 80)
