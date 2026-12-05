set -u
for t in hyp8-bootwitness-camref-openwrtinitblj12r2-800 hyp8-bootwitness-camref-openwrtinitxrd64-800 hyp8-bootwitness-camref-storamicbopt5-2500 hyp8-bootwitness-camref-canonical2500r; do
 python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force "$t" 2>&1 | tail -2
done
python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite';db=sqlite3.connect(p)
for tag in ['hyp8-bootwitness-camref-openwrtinitblj12r2-800','hyp8-bootwitness-camref-openwrtinitxrd64-800','hyp8-bootwitness-camref-storamicbopt5-2500','hyp8-bootwitness-camref-canonical2500r']:
 print(tag,db.execute('select last_cycle,verdict from run where tag=?',(tag,)).fetchone())
PY
