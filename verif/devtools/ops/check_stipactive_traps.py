import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="echo TRAPPCS; grep -E '000000008000009c|00000000800000a0|00000000800000a8|00000000800000b0' /opt/testharness/runs/mc-iqkill-stipactive-t1/output/trace_rvfi_hart_00.dasm 2>/dev/null | head -30; echo COMMITDBG; grep 'commit-dbg' /opt/testharness/runs/mc-iqkill-stipactive-t1/output/mc_stip_active.log 2>/dev/null | head -20; echo AROUND; grep -n '@26' /opt/testharness/runs/mc-iqkill-stipactive-t1/output/trace_rvfi_hart_00.dasm 2>/dev/null | head -20"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
