set -eu
python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-storamic-scalar-bopt-boot hyp8-bootwitness-camref-storamicbopt2500 2>&1 | tail -80
python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in db.execute("select run_tag,test,verdict,max_cycle,n_events,n_pc_samples from run where run_tag like 'hyp8-storamic-scalar-bopt%' or run_tag='hyp8-bootwitness-camref-storamicbopt2500' order by run_tag,test"):
 print(row)
print('checkpoint events:')
for row in db.execute("select run_tag,test,cycle,etype,substr(message,1,180) from event where (run_tag like 'hyp8-storamic-scalar-bopt%' or run_tag='hyp8-bootwitness-camref-storamicbopt2500') and etype like '%storamic%' order by cycle limit 20"):
 print(row)
PY
