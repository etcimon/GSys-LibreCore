import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="grep -a -n -m 20 '0xffffffff808000d2\|0xffffffff808000f2\|0xffffffff80800142' /opt/testharness/runs/hyp8-bootwitness-1cpu-rvfi/output/trace_rvfi_hart_00.dasm"
 p=r.run(cmd,check=False,capture=True,timeout=60)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-1000:])
finally: r.close()
