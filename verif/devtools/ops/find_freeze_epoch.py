import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="awk '/cycprog/ {if ($0 ~ /retired=13480881/) {print; exit}}' /opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/run-hyp8.log; grep cycprog /opt/testharness/runs/hyp8-bootwitness-sfencefix-1cpu/output/run-hyp8.log | awk '$0~/ cyc=5[45][0-9]+0000/' | tail -25"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout[-5000:])
finally:r.close()
