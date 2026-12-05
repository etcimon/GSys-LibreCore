import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
TAG=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtblshzfast500'
remote=r'''
import re
TAG=TAGREP
text=open('/opt/testharness/runs/'+TAG+'/output/run-hyp8.log',errors='replace').read()
rows=[]
for line in text.splitlines():
 m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',line)
 if m:rows.append((int(m.group(1)),int(m.group(2)),int(m.group(3),16)))
print('rows',len(rows),'last',rows[-1] if rows else None)
for start,end in [(20_000_000,40_000_000),(40_000_000,60_000_000),(60_000_000,80_000_000),(80_000_000,100_000_000),(100_000_000,10**10)]:
 sel=[x for x in rows if start<=x[0]<end]
 if len(sel)<2:continue
 low=sum(1 for c,r,pc in sel if pc<0x80000000);phys=sum(1 for c,r,pc in sel if 0x80000000<=pc<0x81000000);virt=len(sel)-low-phys
 dc=sel[-1][0]-sel[0][0];dr=sel[-1][1]-sel[0][1]
 print(start//1000000,end//1000000 if end<10**9 else 'end','n',len(sel),'low<8000k',low,'phys8000',phys,'virt',virt,'lowfrac',round((low+phys)/len(sel),3),'ipc',round(dr/dc,3) if dc else 0)
'''.replace('TAGREP',repr(TAG))
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>/dev/null',capture=True,check=False,timeout=20);print(p.stdout);r.close()
