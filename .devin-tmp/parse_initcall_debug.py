import sys,re,collections
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtfastdbg'
r=th.Remote(th.HOST);r.start_master()
p=r.run('cat /opt/testharness/runs/'+TAG+'/output/uart.txt 2>/dev/null',capture=True,check=False,timeout=15)
r.close()
text=p.stdout
rows=[]
# Typical lines: initcall foo+0x0/0x123 returned 0 after 1234 usecs
for line in text.splitlines():
    m=re.search(r'initcall\s+([^\s]+)\s+returned\s+(-?\d+)\s+after\s+(\d+)\s+usecs',line)
    if m: rows.append((int(m.group(3)),m.group(1),int(m.group(2)),line.strip()))
print('initcall_returns',len(rows))
for us,name,rc,line in sorted(rows,reverse=True)[:40]:
    print('%9d us rc=%d %s'%(us,rc,name))
if len(rows)<10:
    print('--- uart tail ---')
    print('\n'.join(text.splitlines()[-20:]))
