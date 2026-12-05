import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("cat /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/uart.txt 2>/dev/null; echo; echo VERDICT; cat /opt/testharness/runs/hyp8-bootwitness-tidguard-1cpu/output/tidguard-verdict.txt 2>/dev/null | head -8",check=False,capture=True,timeout=25)
 print(p.stdout[-8000:])
finally:r.close()
