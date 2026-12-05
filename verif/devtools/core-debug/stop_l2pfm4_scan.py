import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd="""pid=$(pgrep -f '/opt/testharness/runs/hyp8-witness-l3pf4xpgqr-l2pfm4/output/model/Variane_testharness .*/mc_l3_stride_scan.elf' | head -1); if test -n "$pid"; then kill -TERM "$pid"; echo KILLED_SCAN_PID=$pid; else echo NO_SCAN_PID; fi"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout,end='')
r.close()
