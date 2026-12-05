import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd = r'''echo POSTLOG; cat /opt/testharness/runs/netboot4-postbuild.log 2>/dev/null || true
echo PS; ps -eo pid,etime,cmd | grep -E 'netboot4|Variane_testharness' | grep -v grep | head -20
echo MODEL; ls -l /opt/testharness/runs/hyp8-net-netboot4-pgo-build/output/model/Variane_testharness 2>/dev/null || true
echo LOOP; tail -20 /opt/testharness/runs/hyp8-net-netboot4-loopback/output/run.log 2>/dev/null || true
echo LINUX; ls -l /opt/testharness/runs/hyp8-net-netboot4-linuxboot/output/run-hyp8.log 2>/dev/null || true; tail -20 /opt/testharness/runs/hyp8-net-netboot4-linuxboot/output/run-hyp8.log 2>/dev/null || true'''
p=r.run(cmd,capture=True,check=False,timeout=30)
print(p.stdout)
r.close()
