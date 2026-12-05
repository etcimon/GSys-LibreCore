import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="cat /opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/witness.json 2>/dev/null; echo LOG; tail -15 /opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/run-hyp8.log 2>/dev/null; echo UART; tail -5 /opt/testharness/runs/hyp8-bootwitness-miswrap-1cpu/output/uart.txt 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=30)
 print(p.stdout)
 if p.stderr: print('STDERR',p.stderr[-500:])
finally: r.close()
