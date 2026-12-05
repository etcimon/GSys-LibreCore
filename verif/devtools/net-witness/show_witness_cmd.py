import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 for t in ['hyp8-bootwitness-squashfix3-1cpu','hyp8-bootwitness-miswrap-1cpu']:
  p=r.run(f"echo ===$t; ls /opt/testharness/runs/{t} 2>/dev/null; echo CMD; ps -eo args | grep '[V]ariane_testharness' | grep {t} || true; echo META; cat /opt/testharness/runs/{t}/cmd.txt /opt/testharness/runs/{t}/env.txt /opt/testharness/runs/{t}/metadata.json 2>/dev/null | head -80",check=False,capture=True,timeout=20)
  print(p.stdout)
finally:r.close()
