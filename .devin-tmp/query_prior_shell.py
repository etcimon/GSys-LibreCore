import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import sqlite3
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
cur=con.cursor();tag='hyp8-osbi-scalar-r127m'
print('run',cur.execute('select id,tag,test,kind,rev,int_tag,model_sha,elf,budget,last_cycle,verdict,argv from run where tag=?',(tag,)).fetchall())
rid=cur.execute('select id from run where tag=?',(tag,)).fetchone()[0]
for pat in ['%Linux version%','%Memory:%','%Unpacking initramfs%','%Freeing initrd%','%clk: Disabling%','%Run /init%','%procd%','%press Enter%','%can.t access tty%','%shell%','%Please%']:
 print('PAT',pat,cur.execute('select cycle,substr(text,1,150) from uart where run_id=? and text like ? order by cycle limit 10',(rid,pat)).fetchall())
print('last uart')
for row in cur.execute('select cycle,substr(text,1,160) from uart where run_id=? order by cycle desc,line_no desc limit 35',(rid,)):print(row)
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=20);print(p.stdout);r.close()
