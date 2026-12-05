import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''echo FW; cat /opt/testharness/runs/hyp8-net-coherent-firmware/output/* 2>/dev/null | head -80; echo FWFILES; find /opt/testharness/runs/hyp8-net-coherent-firmware/output -maxdepth 1 -type f -printf '%f\n' 2>/dev/null | head -30; echo CURRENT; O=/opt/testharness/runs/hyp8-net-current-pgo-build/output; tail -30 $O/build-harness.log 2>/dev/null; tail -20 $O/model/build.log 2>/dev/null; test -f $O/results.json && cat $O/results.json | grep -E '"status"|"rc"|modelSha256' | head -12'''
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
