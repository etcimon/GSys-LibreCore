import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='echo PRIMARY; tail -80 /opt/testharness/runs/hyp8-bootwitness-iqkill-1cpu/output/run-hyp8.log 2>/dev/null; echo UART; tail -8 /opt/testharness/runs/hyp8-bootwitness-iqkill-1cpu/output/uart.txt 2>/dev/null; echo LONGTAIL; tail -20 /opt/testharness/runs/hyp8-bootwitness-iqkill-long1/output/run-hyp8.log 2>/dev/null'
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
r.close()
