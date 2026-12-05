import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 p=r.run("sed -n '1,130p' /opt/testharness/runs/mc-iqkill-sstc-t2/output/trace_rvfi_hart_00.dasm 2>/dev/null",check=False,capture=True,timeout=20);print(p.stdout)
finally:r.close()
