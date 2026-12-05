import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd=r'''echo POST; cat /opt/testharness/runs/netboot4-postbuild.log 2>/dev/null || true
echo MODEL; ls -l /opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/model/Variane_testharness 2>/dev/null || true
echo MAKE; ps -p 2406574 -o pid,etime,cmd 2>/dev/null || true
echo LOOP; grep -aE 'SUCCESS|FAILED|TERMINATED' /opt/testharness/runs/hyp8-net-netboot4-loopback/output/run.log 2>/dev/null | tail -5 || true
echo LINUX; cat /opt/testharness/runs/hyp8-net-netboot4-linuxboot/output/witness.pid 2>/dev/null || true; tail -5 /opt/testharness/runs/hyp8-net-netboot4-linuxboot/output/run-hyp8.log 2>/dev/null || true'''
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
