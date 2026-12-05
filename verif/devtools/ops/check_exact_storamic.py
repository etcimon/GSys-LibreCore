import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
cmd='''
for t in hyp8-storamic-aggregate-t1 hyp8-storamic-csrfix-aggregate-t1; do
 echo ===$t
 ls -ld /opt/testharness/runs/$t /opt/testharness/runs/$t/output/model/Variane_testharness 2>&1
 test -f /opt/testharness/runs/$t/output/results.json && python3 -c "import json;j=json.load(open('/opt/testharness/runs/$t/output/results.json'));print(j.get('status'),j.get('build',{}).get('modelSha256'),j.get('build',{}).get('simPgoApplied'),j.get('resumedFrom'))"
 test -f /opt/testharness/runs/$t/output/command-build.json && cat /opt/testharness/runs/$t/output/command-build.json | head -80
done
'''
r=th.Remote(th.HOST);r.start_master();p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
