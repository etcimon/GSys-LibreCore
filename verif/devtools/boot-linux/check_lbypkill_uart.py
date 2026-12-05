import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 for tag in ['hyp8-bootwitness-lbypkill-1cpu','hyp8-bootwitness-lbypkill-long1']:
  p=r.run(f"echo ==={tag}; wc -c /opt/testharness/runs/{tag}/output/uart.txt 2>/dev/null; tr '\r' '\n' < /opt/testharness/runs/{tag}/output/uart.txt 2>/dev/null | tail -45",check=False,capture=True,timeout=25)
  print(p.stdout[-7000:])
finally:r.close()
