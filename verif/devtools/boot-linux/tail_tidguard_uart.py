import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("tail -c 3500 /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/uart.txt 2>/dev/null",check=False,capture=True,timeout=25)
 print(p.stdout[-4000:])
finally:r.close()
