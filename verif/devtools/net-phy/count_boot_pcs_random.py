import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import re,collections
for d in ['hyp8-bootwitness-iqkill-fasttime','hyp8-bootwitness-iqkill-canonical400']:
 print('===',d)
 txt=open('/opt/testharness/runs/'+d+'/output/run-hyp8.log',errors='replace').read()
 rows=[]
 for m in re.finditer(r'cyc=(\d+).*?last_pc=(ffffffff[0-9a-f]+)',txt):
  cyc=int(m.group(1))
  if cyc>=60000000: rows.append((cyc,m.group(2)))
 pcs=[pc for cyc,pc in rows]
 c=collections.Counter(pcs)
 print('samples',len(pcs),'unique',len(c),'range',rows[0][0] if rows else 0,rows[-1][0] if rows else 0,'top')
 for pc,n in c.most_common(20): print(n,pc)
 print('exact key pcs')
 for pc in ['ffffffff8065fdea','ffffffff8065ff1c','ffffffff804ab014','ffffffff804ab11a','ffffffff804ab134','ffffffff804ab03c','ffffffff80657a32','ffffffff80657a48','ffffffff80657a8e']:
  print(pc,c.get(pc,0))
 print('prefix counts')
 for pref in ['8065fd','8065fe','8065ff','804ab0','804ab1','80657a','80657b','80142','802c','802bd','803619','80361a','80361b','803612','80360d']:
  print(pref,sum(n for pc,n in c.items() if pc.startswith('ffffffff'+pref)))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=35)
print(p.stdout);print(p.stderr[-300:])
r.close()
