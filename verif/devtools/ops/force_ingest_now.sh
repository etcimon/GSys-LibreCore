python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --runs-root /opt/testharness/runs --force \
 hyp8-bootwitness-camref-canonical2500r \
 hyp8-bootwitness-camref-openwrtinitblj12-800 \
 hyp8-bootwitness-camref-openwrtblshzmini64-500 \
 hyp8-bootwitness-camref-storamicbopt2500 2>&1 | tail -30
python3 - <<'PY'
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-storamicbopt2500']:
 print(tag,con.execute('select verdict,last_cycle,ingested_utc from run where tag=? and test=?',(tag,'boot')).fetchone())
con.close()
PY
