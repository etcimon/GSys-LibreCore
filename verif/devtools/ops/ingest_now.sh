for t in hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-storamicbopt5-2500 hyp8-bootwitness-camref-canonical2500r; do python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force "$t" 2>&1|tail -1; done
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for t in ['hyp8-bootwitness-camref-openwrtinitxrd64-800','hyp8-bootwitness-camref-storamicbopt5-2500','hyp8-bootwitness-camref-canonical2500r']:
 print(t,db.execute('select last_cycle,verdict from run where tag=?',(t,)).fetchone())
PY
