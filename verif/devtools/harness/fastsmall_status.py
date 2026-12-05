import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="ps -eo pid,etime,cmd | grep hyp8-bootwitness-iqkill-fastsmall | grep -v grep; echo TAIL; tail -20 /opt/testharness/runs/hyp8-bootwitness-iqkill-fastsmall/output/run-hyp8.log 2>&1; echo UARTTAIL; tail -c 500 /opt/testharness/runs/hyp8-bootwitness-iqkill-fastsmall/output/uart.txt 2>&1"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout)
finally:r.close()
