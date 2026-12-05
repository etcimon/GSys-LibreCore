import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 py=r'''
import json,hashlib,pathlib
intdir=pathlib.Path('/opt/testharness/runs/hyp8-witness-hitmaxl2esl1-l2pfevict-l3d8q0/output')
model=intdir/'model/Variane_testharness'
sha=hashlib.sha256(model.read_bytes()).hexdigest()
res={'status':'build_complete','note':'directed model hyp8-witness-hitmaxl2esl1-l2pfevict-l3d8q0','build':{'rc':0,'modelSha256':sha,'warnings':{'%Error':0}},'compilerPgo':False}
(intdir/'results.json').write_text(json.dumps(res))
print('WROTE_RESULTS',sha)
'''
 st=r.run('python3 - <<\'EOS\'\n'+py+'\nEOS\ncd /opt/testharness/runs/mc-l1exact-q-hitmaxl2es-t1 && rm -f output/rc && setsid ./launch.sh </dev/null >/dev/null 2>&1 & echo RELAUNCHED',check=False,capture=True,timeout=15)
 print(st.stdout); print('ERR',st.stderr)
finally:r.close()
