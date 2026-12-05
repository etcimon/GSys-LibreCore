import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='ls -la /opt/testharness/runs/hyp8-net-netboot3-pgo-build; for f in /opt/testharness/runs/hyp8-net-netboot3-pgo-build/*.log /opt/testharness/runs/hyp8-net-netboot3-pgo-build/output/*.log /opt/testharness/runs/hyp8-net-netboot3-pgo-build/result.json; do echo ---$f; test -f $f && tail -80 $f; done'
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
