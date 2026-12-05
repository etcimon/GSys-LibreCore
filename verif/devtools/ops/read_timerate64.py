import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import json,re,os
p='/opt/testharness/runs/mc-iqkill-timerate64-t1/output/mc-directed-results.json'
if os.path.exists(p):
 j=json.load(open(p)); t=j['tests']['mc_time_rate']; print('state',t['state'],'cycles',t['cycles'])
else: print('no json')
q='/opt/testharness/runs/mc-iqkill-timerate64-t1/output/mc_time_rate.log'
if os.path.exists(q):
 s=open(q).read()
 print('endtest',re.findall(r'end_of_test[^\n]*',s)[-1:])
 print('success',re.findall(r'SUCCESS[^\n]*',s)[-2:])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',check=False,capture=True,timeout=20)
print(p.stdout);print(p.stderr[-200:]);r.close()
