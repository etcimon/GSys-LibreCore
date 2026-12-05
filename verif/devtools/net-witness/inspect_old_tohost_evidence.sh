TAG=hyp8-bootwitness-camref-openwrtinitblj12-800
echo tail-events
tail -80 /opt/testharness/runs/$TAG/output/run-hyp8.log 2>/dev/null | grep -a -E 'rvfi|tohost|memcpy|FAILED|mc_verdict' | tail -30
echo verdict-db
python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite';db=sqlite3.connect(p)
for r in db.execute("select id,verdict,last_cycle from run where tag='hyp8-bootwitness-camref-openwrtinitblj12-800'"):
 print(r)
 for e in db.execute('select cycle,class,etype,addr,pc,aux,detail from event where run_id=? order by cycle desc limit 8',(r[0],)):
  print(' ',e)
PY
