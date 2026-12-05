import sys,re
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtfastuartdbgnh600'
r=th.Remote(th.HOST);r.start_master()
p=r.run('cat /opt/testharness/runs/'+TAG+'/output/uart.txt 2>/dev/null',capture=True,check=False,timeout=15)
r.close()
text=p.stdout
rows=[];calls=[];returned=set()
for line in text.splitlines():
    m=re.search(r'\bcalling\s+([^\s+]+)(?:\+[^\s]*)?\s+@',line)
    if m:
        calls.append((m.group(1),line.strip()))
    m=re.search(r'\binitcall\s+([^\s+]+)(?:\+[^\s]*)?\s+returned\s+(-?\d+)\s+after\s+(\d+)\s+usecs',line)
    if m:
        returned.add(m.group(1));rows.append((int(m.group(3)),m.group(1),int(m.group(2)),line.strip()))
print('initcall_calls',len(calls),'returns',len(rows),'distinct_returned',len(returned))
if calls:
    tail=calls[-8:]
    print('last_calls')
    for name,line in tail:
        print(('RETURNED ' if name in returned else 'PENDING  ')+name+'  '+line)
print('top_returns')
for us,name,rc,line in sorted(rows,reverse=True)[:40]:
    print('%9d us rc=%d %s'%(us,rc,name))
if len(rows)<10:
    print('--- uart tail ---')
    print('\n'.join(text.splitlines()[-20:]))
