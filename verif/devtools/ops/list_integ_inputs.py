import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
    cmd="python3 -c \"import json; d=json.load(open('/opt/testharness/runs/hyp8-integ-poshead-sfencefix/output/results.json')); print('\n'.join(sorted(d.get('inputs',{}))))\""
    p=r.run(cmd,check=False,capture=True,timeout=20)
    print(p.stdout)
finally:r.close()
