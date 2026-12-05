import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''R=/opt/testharness/runs/hyp8-net-loopback-build/output
for f in $R/model/build.log $R/build-harness.log; do echo ===$f; grep -n "%Error\|error:" $f 2>/dev/null | head -30; echo TAIL; tail -80 $f 2>/dev/null; done'''
p=r.run(cmd,capture=True,check=False,timeout=20)
print(p.stdout);r.close()
