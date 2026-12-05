#!/usr/bin/env python3
"""Extract final boot-acceptance evidence for a witness from the trace DB."""
import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tag=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-canonical2500r'
remote=r'''
import sqlite3,json,os,hashlib
import sys
tag=sys.argv[1]
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite');cur=con.cursor()
row=cur.execute('select id,last_cycle,verdict from run where tag=? order by id desc limit 1',(tag,)).fetchone()
print('RUN',json.dumps({'tag':tag,'row':row}))
if not row:raise SystemExit
rid=row[0]
try:
 print('EVENTS',cur.execute('select count(*) from event where run_id=?',(rid,)).fetchone()[0])
except Exception: pass
print('UART_EVENTS',cur.execute('select count(*) from uart where run_id=?',(rid,)).fetchone()[0])
print('PC_SAMPLES',cur.execute('select count(*) from pc_sample where run_id=?',(rid,)).fetchone()[0])
for pat in ['Linux version','Memory:','Unpacking initramfs','Freeing initrd','SDHCI platform','PF_INET6','8021q','clk: Disabling unused','Freeing unused kernel image','Run /init','Run /bin/sh','procd','job control','Please press Enter','Kernel panic','Oops','BUG:']:
 rows=cur.execute('select cycle,text from uart where run_id=? and text like ? order by cycle limit 2',(rid,'%'+pat+'%')).fetchall()
 print('MILESTONE',pat,json.dumps(rows))
print('UART_TAIL')
for x in cur.execute('select cycle,text from uart where run_id=? order by cycle desc limit 30',(rid,)).fetchall()[::-1]:print(json.dumps(x))
for fn in ['witness.json','postpass-resume.json']:
 p='/opt/testharness/runs/'+tag+'/output/'+fn
 print(fn,open(p).read()[:4000] if os.path.exists(p) else 'missing')
'''
enc=base64.b64encode(remote.encode()).decode()
cmd='echo '+enc+'|base64 -d|python3 - '+tag+' 2>&1'
r=th.Remote(th.HOST);r.start_master();p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
