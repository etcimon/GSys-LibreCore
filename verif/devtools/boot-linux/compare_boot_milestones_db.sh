python3 - <<'PY'
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tags=['hyp8-bootwitness-camref-openwrtinitblj12-800','hyp8-bootwitness-camref-openwrtinitxrd64-800']
keys=['Linux version','Memory:','SLUB:','workingset','squashfs','serial8250','ttyS0','clk: Disabling','Run /init','Freeing initrd']
for tag in tags:
 row=db.execute('select id,last_cycle,verdict from run where tag=?',(tag,)).fetchone();print('\n',tag,row)
 if not row:continue
 rid=row[0]
 for k in keys:
  r=db.execute("select min(cycle),substr(raw,1,120) from event where run_id=? and class='uart' and raw like ?",(rid,'%'+k+'%')).fetchone()
  if r and r[0] is not None:print(k,r[0],r[1])
 print('uart classes',db.execute("select count(*) from event where run_id=? and class='uart'",(rid,)).fetchone()[0])
PY
