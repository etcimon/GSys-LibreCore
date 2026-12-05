python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for row in db.execute("select tag,test,verdict,last_cycle from run where tag like 'hyp8-storamic-scalar-bopt%' or tag='hyp8-bootwitness-camref-storamicbopt2500' order by tag,test"):
 print('RUN',row)
print('events:')
q='''select r.tag,r.test,e.cycle,e.etype,substr(e.raw,1,180) from event e join run r on r.id=e.run_id where (r.tag like 'hyp8-storamic-scalar-bopt%' or r.tag='hyp8-bootwitness-camref-storamicbopt2500') order by e.cycle limit 40'''
for row in db.execute(q): print(row)
PY
