import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="grep -n -A80 -B10 '80000098' /opt/testharness/runs/mc-iqkill-stipactive-t1/output/trace_rvfi_hart_00.dasm 2>/dev/null | head -120"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
