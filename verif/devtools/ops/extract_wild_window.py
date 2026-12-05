import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="sed -n '15280460,15280620p' /opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
