import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''ps -eo pid,etime,pcpu,pmem,cmd | grep -E 'hyp8-net-netboot2|Vg6lc_testharness' | grep -v grep | head -20; echo MAKETAIL; tail -5 /opt/testharness/runs/hyp8-net-netboot2-pgo-build/output/model/build.log'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
