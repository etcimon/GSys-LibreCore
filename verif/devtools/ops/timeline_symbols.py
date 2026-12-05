import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import re
for d in ['hyp8-bootwitness-iqkill-canonical400','hyp8-bootwitness-iqkill-fastsmall']:
 txt=open('/opt/testharness/runs/'+d+'/output/run-hyp8.log',errors='replace').read()
 rows=[]
 for m in re.finditer(r'cyc=(\d+).*?last_pc=([0-9a-f]+)',txt):
  cyc=int(m.group(1));pc=int(m.group(2),16)
  if cyc>=45000000:rows.append((cyc,pc))
 print('===',d)
 print(' '.join(f'{c//1000000}:{pc:x}' for c,pc in rows[-120:]))
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=30)
open('/home/etcim/cva6-remote-runs/pc_timelines.txt','w').write(p.stdout)
print(p.stdout[:1000])
r.close()
