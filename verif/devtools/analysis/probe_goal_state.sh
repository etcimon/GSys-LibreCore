python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --runs-root /opt/testharness/runs --force \
 hyp8-bootwitness-camref-canonical2500r \
 hyp8-bootwitness-camref-openwrtinitblj12-800 \
 hyp8-bootwitness-camref-openwrtblshzmini64-500 \
 hyp8-bootwitness-camref-storamicbopt2500 \
 hyp8-bootwitness-camref-storamicbopt2-2500 2>&1 | tail -20
python3 - <<'PY'
import sqlite3, time
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tags=['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtblshzmini64-500','hyp8-bootwitness-camref-storamicbopt2500','hyp8-bootwitness-camref-storamicbopt2-2500']
print('RUNS')
for tag in tags:
 row=con.execute('select id,verdict,last_cycle,ingested_utc from run where tag=? and test="boot"',(tag,)).fetchone()
 print(tag,row)
 if row:
  r=row[0]
  print(' lastuart',con.execute('select text from uart where run_id=? order by line_no desc limit 1',(r,)).fetchone())
  print(' lastcensus',con.execute('select cycle,ret,ipc from census where run_id=? order by cycle desc limit 1',(r,)).fetchone())
print('ERRORS')
for tag in tags:
 row=con.execute('select id from run where tag=? and test="boot"',(tag,)).fetchone()
 if not row: continue
 r=row[0]
 for row2 in con.execute('select line_no,text from uart where run_id=? and (text like "%Kernel panic%" or text like "%Oops%" or text like "%BUG:%" or text like "%Error%") order by line_no desc limit 3',(r,)):
  print(tag,row2)
con.close()
PY
echo PROC
for p in 216539 1033944 1178074 1299106 1342810; do ps -o pid,etime,pcpu,psr,stat,comm -p $p 2>/dev/null | tail -1; done
echo CKPTERR
grep -h -E 'STORAMIC_CKPT_(ERROR|VIOLATION)|checkpoint.*error|%Error' /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2500/output/run-hyp8.log /opt/testharness/runs/hyp8-bootwitness-camref-storamicbopt2-2500/output/run-hyp8.log 2>/dev/null | tail -10 || true
