import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtinitzlog8-800'
remote='''
import sqlite3,re
TAG=TAGREP
con=sqlite3.connect('/opt/testharness/tracedb/hyp8-trace.sqlite')
rows=con.execute("select u.cycle,u.ktime,u.text from uart u join run r on u.run_id=r.id where r.tag=? order by u.line_no",(TAG,)).fetchall()
print('uart_rows',len(rows))
calls={};done=[]
for cyc,kt,text in rows:
 m=re.search(r'calling\s+([^+ ]+)\+0x',text)
 if m: calls[m.group(1)]=(cyc,kt,text);continue
 m=re.search(r'initcall\s+([^+ ]+)\+0x.* returned (-?\d+) after (\d+) usecs',text)
 if m:
  name=m.group(1);start=calls.get(name)
  dc=(cyc-start[0]) if start else -1;dk=(kt-start[1]) if start else -1
  done.append((dc,m.group(3),name,int(m.group(2)),cyc,start[0] if start else 0,dk))
print('returns',len(done),'pending',len(set(calls)-{x[2] for x in done}))
print('top by core cycles: dcyc usecs name rc endcyc startcyc vkdelta')
for x in sorted(done,reverse=True)[:30]: print(*x)
pending=sorted((v[0],k) for k,v in calls.items() if k not in {x[2] for x in done})
print('pending oldest: startcyc name')
for x in pending[:15]:print(*x)
'''.replace('TAGREP',repr(TAG))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=20);print(p.stdout);r.close()
