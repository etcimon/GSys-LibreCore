import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
remote=r'''
from pathlib import Path
import json,os,subprocess
runs=Path('/opt/testharness/runs')
print('STORAMIC RUNS')
for d in sorted(runs.glob('*storamic*')):
 print('DIR',d.name)
 r=d/'output/results.json'
 if r.is_file():
  try:
   j=json.loads(r.read_text())
   print(' status',j.get('status'),'buildrc',j.get('build',{}).get('rc'),'modelsha',j.get('build',{}).get('modelSha256'),'pgo',j.get('build',{}).get('simPgoApplied'),'nattune',j.get('build',{}).get('nativeTuning'))
   print(' resumedFrom',j.get('resumedFrom'),'guardProcs',len(j.get('guard',{}).get('processes',[])))
  except Exception as e: print(' results err',e)
 w=d/'output/witness.json'
 if w.is_file():
  try:
   x=json.loads(w.read_text());print(' witness pid',x.get('pid'),'elfsha',x.get('elfSha256'),'intTag',x.get('intTag'))
  except Exception as e: print(' witness err',e)
print('HYPS INTEG')
for d in sorted(runs.glob('hyp8-integ*')):
 r=d/'output/results.json'
 if r.is_file():
  try:
   j=json.loads(r.read_text());print(d.name,j.get('status'),j.get('build',{}).get('modelSha256'),j.get('build',{}).get('simPgoApplied'))
  except Exception as e: print(d.name,'err',e)
print('DTS CANDIDATES')
for pat in ['/opt/testharness/smt2pkg/lean/*.dts','/opt/testharness/smt2pkg/*.dts']:
 for f in sorted(Path('/').glob(pat.lstrip('/'))):
  print('FILE',f)
print('HOST')
print(subprocess.run(['sh','-c','nproc; uptime; free -g | head -2; ps -eo pid,psr,pcpu,pmem,args | grep Variane_testharness | grep -v grep'],capture_output=True,text=True).stdout)
'''
r=th.Remote(th.HOST);r.start_master();enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+'|base64 -d|python3 2>&1',capture=True,check=False,timeout=30);print(p.stdout);print(p.stderr);r.close()
