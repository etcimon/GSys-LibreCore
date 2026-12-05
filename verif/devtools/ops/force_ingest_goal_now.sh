set -u
for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-stqloopfixmini64-200 hyp8-bootwitness-camref-stqloopfix2mini64-200 hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800; do
 echo ===ingest:$t
 python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force "$t" 2>&1 | tail -2
done
python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite';db=sqlite3.connect(p)
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-stqloopfixmini64-200','hyp8-bootwitness-camref-stqloopfix2mini64-200','hyp8-bootwitness-camref-openwrtinitxrdzfast0imcr8sf-800']:
 r=db.execute('select id,last_cycle,verdict from run where tag=?',(tag,)).fetchone()
 print(tag,r)
 if r:
  for key in ['Run /bin/sh','Run /init','Please press Enter','job control','procd','Freeing initrd','clk: Disabling unused clocks','Kernel panic','Oops','BUG:']:
   x=db.execute('select cycle,text from uart where run_id=? and text like ? order by line_no limit 1',(r[0],'%'+key+'%')).fetchone()
   if x: print(' ',key,x[0],x[1][:120])
  pcs=db.execute('select cycle,pc from pc_sample where run_id=? order by cycle desc limit 3',(r[0],)).fetchall();print(' pcs',pcs)
db.close()
PY
