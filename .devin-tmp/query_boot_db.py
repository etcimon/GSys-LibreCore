import base64,sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
script=r'''
import sqlite3
db=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
tags=['hyp8-bootwitness-camref-openwrt64sbi1m','hyp8-bootwitness-camref-openwrt64sbi1mup','hyp8-bootwitness-camref-openwrt64sbi1msh','hyp8-bootwitness-camref-canonical800r','hyp8-bootwitness-camref-canonical2500r','hyp8-bootwitness-camref-openwrtfastuartdbg600']
for tag in tags:
    row=db.execute('select id,last_cycle,verdict,ingested_utc from run where tag=? order by id desc limit 1',(tag,)).fetchone()
    print('===',tag,row)
    if not row: continue
    rid=row[0]
    rows=db.execute("select line_no,cycle,ktime,text from uart where run_id=? and (text like '%smp:%' or text like '%clocksource%' or text like '%unaligned%' or text like '%NET:%' or text like '%DMA:%' or text like '%Run %init%' or text like '%init: Console%' or text like '%procd%' or text like '%press Enter%' or text like '%can''t access tty%' or text like '%random:%' or text like '%panic%' or text like '%Oops%' or text like '%BUG:%') order by line_no desc limit 12",(rid,)).fetchall()
    for x in reversed(rows): print(x)
'''
b64=base64.b64encode(script.encode()).decode()
r=th.Remote(th.HOST);r.start_master()
p=r.run('printf %s '+b64+' | base64 -d | python3',capture=True,check=False,timeout=30)
print(p.stdout)
if p.stderr: print(p.stderr[-500:],file=sys.stderr)
r.close()
