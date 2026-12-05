import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''echo POST; cat /opt/testharness/runs/netboot3-postbuild.log 2>/dev/null || true
echo MODEL; ls -l /opt/testharness/runs/hyp8-net-netboot3-pgo-build/output/model/Variane_testharness 2>/dev/null || true
echo BUILDTAIL; tail -12 /opt/testharness/runs/hyp8-net-netboot3-pgo-build/output/model/build.log 2>/dev/null || true
echo LOOP; grep -aE "SUCCESS|FAILED|TERMINATED" /opt/testharness/runs/hyp8-net-netboot3-loopback/output/run.log 2>/dev/null | tail -5 || true'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
