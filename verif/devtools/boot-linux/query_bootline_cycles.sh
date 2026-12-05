python3 - <<'PY'
import sqlite3
p='/opt/testharness/tracedb/hyp8-trace.sqlite'
db=sqlite3.connect(p)
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-storamicbopt2-2500','hyp8-bootwitness-camref-openwrtinitblj12-800']:
 print('===',tag)
 rid=db.execute('select id from run where tag=? order by id desc limit 1',(tag,)).fetchone()
 if not rid: print('no run');continue
 rid=rid[0]
 for key in ['Linux version','Memory:','SLUB:','DMA: preallocated','clocksource: Switched','printk: console','Freeing initrd','jffs2','clk: Disabling','Run /init','Please press Enter']:
  rows=db.execute('select cycle,text from uart where run_id=? and text like ? order by line_no limit 2',(rid,'%'+key+'%')).fetchall()
  print(key,rows)
PY
