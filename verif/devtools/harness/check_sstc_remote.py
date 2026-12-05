import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="echo FILES; ls /opt/testharness/runs/mc-iqkill-sstcpoll-t1/output 2>/dev/null; echo LOG; tail -35 /opt/testharness/runs/mc-iqkill-sstcpoll-t1/output/mc_sstc_poll.log 2>/dev/null; echo RVFI; tail -30 /opt/testharness/runs/mc-iqkill-sstcpoll-t1/output/trace_rvfi_hart_00.dasm 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=20);print(p.stdout)
finally:r.close()
