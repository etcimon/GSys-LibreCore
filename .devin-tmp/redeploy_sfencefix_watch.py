import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("kill 2984749 2>/dev/null || true; echo killed-old",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
