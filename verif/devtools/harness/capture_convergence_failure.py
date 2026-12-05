#!/usr/bin/env python3
"""Capture compact convergence-failure context from a witness run log."""
import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
tag=sys.argv[1] if len(sys.argv)>1 else 'hyp8-bootwitness-camref-openwrtblshzmini64-500'
remote=r'''
import sys,re,os
tag=sys.argv[1]; log='/opt/testharness/runs/'+tag+'/output/run-hyp8.log'
print('TAG',tag,'exists',os.path.exists(log))
if not os.path.exists(log):raise SystemExit
lines=open(log,errors='replace').read().splitlines()
idx=[i for i,x in enumerate(lines) if 'Active region did not converge' in x or '%Error' in x]
print('ERROR_LINES',len(idx),idx[-5:])
if idx:
 n=idx[-1]; lo=max(0,n-90); hi=min(len(lines),n+15)
 print('CONTEXT_BEGIN')
 for x in lines[lo:hi]:
  if ('[ptw-err]' in x or '[cycprog]' in x or 'trigger index' in x or '%Error' in x or 'Active region' in x):print(x)
 print('CONTEXT_END')
print('PTW_TAIL')
for x in [x for x in lines if '[ptw-err]' in x][-20:]:print(x)
print('LAST_PROGRESS')
for x in [x for x in lines if '[cycprog]' in x][-15:]:print(x)
'''
enc=base64.b64encode(remote.encode()).decode();r=th.Remote(th.HOST);r.start_master();p=r.run('echo '+enc+'|base64 -d|python3 - '+tag+' 2>&1',capture=True,check=False,timeout=25);print(p.stdout);r.close()
