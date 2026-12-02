python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
for tag in ['hyp8-bootwitness-camref-canonical2500r','hyp8-osbi-scalar-r127m']:
 row=c.execute('select id,last_cycle,verdict from run where tag=?',(tag,)).fetchone();print('TAG',tag,row)
 if not row:continue
 rid=row[0]
 for key in ['io scheduler mq-deadline','switchtec','Serial: 8250','console [ttyS0] enabled','usb-storage','EDAC DEVICE0','sdhci: Secure Digital','clk: Disabling unused clocks','Run /init','Run /bin/sh','Please press Enter','procd','job control']:
  x=c.execute('select min(cycle),max(cycle),count(*) from uart where run_id=? and text like ?',(rid,'%'+key+'%')).fetchone()
  print(' ',key,x)
PY
