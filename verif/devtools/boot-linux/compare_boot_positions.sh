python3 - <<'PY'
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
def rid(tag): return con.execute('select id from run where tag=? and test="boot"',(tag,)).fetchone()[0]
def near_census(r,c):
 return con.execute('select cycle,ret,ipc from census where run_id=? and cycle<=? order by cycle desc limit 1',(r,c)).fetchone()
for cyc in [5000000,10000000,14000000]:
 print('cycle',cyc)
 for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2500']:
  r=rid(tag); print(tag,near_census(r,cyc))
print('recent pc top')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2500','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500']:
 r=rid(tag); last=con.execute('select max(cycle) from pc_sample where run_id=?',(r,)).fetchone()[0]
 print('\n',tag,'last',last)
 for row in con.execute('select pc,region,count(*) from pc_sample where run_id=? and cycle>? group by pc,region order by count(*) desc limit 12',(r,last-1000000)):
  print(row)
print('uart last lines')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-storamicbopt2500']:
 r=rid(tag); print('\n',tag)
 for row in con.execute('select line_no,text from uart where run_id=? order by line_no desc limit 8',(r,)): print(row)
con.close()
PY
echo BOPT2PROC
ps -o pid,psr,pcpu,etime,stat,args -p 1322470 2>/dev/null || echo training-done
ls -l /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/model/Variane_testharness /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/results.json 2>/dev/null || true
tail -12 /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt2/output/build-harness.log 2>/dev/null || true
