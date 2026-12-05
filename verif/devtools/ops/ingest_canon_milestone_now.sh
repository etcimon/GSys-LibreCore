python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-canonical2500r 2>&1 | tail -2
python3 - <<'PY'
import sqlite3
c=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
r=c.execute('select id,last_cycle,verdict from run where tag=?',('hyp8-bootwitness-camref-canonical2500r',)).fetchone();print('run',r)
rid=r[0]
for key in ['io scheduler mq-deadline','switchtec','Serial: 8250','ttyS0 at MMIO','console [ttyS0] enabled','usb-storage','EDAC DEVICE0','sdhci: Secure Digital','clk: Disabling unused clocks','Run /init','Run /bin/sh','Please press Enter','procd']:
 rows=c.execute('select cycle,text from uart where run_id=? and text like ? order by cycle limit 3',(rid,'%'+key+'%')).fetchall()
 print(key,[(x[0],x[1][:110]) for x in rows])
PY
