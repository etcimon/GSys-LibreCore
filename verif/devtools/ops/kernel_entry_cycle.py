import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tags=sys.argv[1:] or ['hyp8-bootwitness-camref-openwrtblsh300']
remote='''
import re,sys
tags=sys.argv[1:]
for tag in tags:
 log='/opt/testharness/runs/'+tag+'/output/run-hyp8.log'
 first=None;last=None
 for line in open(log,errors='replace'):
  if 'cycprog' not in line:continue
  m=re.search(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)',line)
  if not m:continue
  cyc,ret,pc=int(m.group(1)),int(m.group(2)),int(m.group(3),16)
  if pc>=0xffffffff80000000:
   if first is None:first=(cyc,ret,pc)
   last=(cyc,ret,pc)
 print(tag,'first_virtual_kernel',first,'last',last)
'''
r=th.Remote(th.HOST);r.start_master();script='import sys\nsys.argv=["x"]+'+repr(tags)+'\n'+remote.replace('import sys,sys','import sys')
enc=base64.b64encode((remote.replace('tags=sys.argv[1:]','tags='+repr(tags))).encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=15);print(p.stdout);r.close()
