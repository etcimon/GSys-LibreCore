import sys,base64
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
remote=r'''
import json
x=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-camref2/output/results.json'))
print('status',x.get('status'))
print('model',x.get('build',{}).get('modelSha256'))
print('sourceFiles',x.get('sourceFiles'))
print('lint',x.get('lint'))
print('buildkeys',{k:x.get('build',{}).get(k) for k in ['status','warnings','errors','pgo']})
print('testkeys',list(x.keys()))
for key in ['smokes','tests','testResults']:
 if key in x:
  print(key,x[key])
'''
enc=base64.b64encode(remote.encode()).decode();p=r.run('echo '+enc+' | base64 -d | python3',capture=True,check=False,timeout=20);print(p.stdout);print(p.stderr[-500:]);r.close()
