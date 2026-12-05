import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import re,collections
for d in ['hyp8-bootwitness-iqkill-fasttime','hyp8-bootwitness-iqkill-canonical400','hyp8-bootwitness-iqkill-fastsmall']:
 txt=open('/opt/testharness/runs/'+d+'/output/run-hyp8.log',errors='replace').read()
 rows=[]
 for m in re.finditer(r'cyc=(\d+).*?last_pc=([0-9a-f]+)',txt):
  cyc=int(m.group(1));pc=int(m.group(2),16)
  if cyc>=50000000:rows.append((cyc,pc))
 print('===',d,'n',len(rows))
 cats=collections.Counter('kernelhi' if pc>=0xffffffff80000000 else 'lowuser' if pc<0x80000000 else 'other' for cyc,pc in rows)
 print(cats)
 print('low examples',[(cyc,hex(pc)) for cyc,pc in rows if pc<0x80000000][:12])
 print('non-random recent',[(cyc,hex(pc)) for cyc,pc in rows[-40:] if not (0xffffffff802bd000<=pc<0xffffffff802c3000 or 0xffffffff80657b00<=pc<0xffffffff80657c80)][:10])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
print(p.stdout);print(p.stderr[-200:]);r.close()
