import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run('pkill -f sfencefix-watch.sh 2>/dev/null || true; echo restarted',check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
