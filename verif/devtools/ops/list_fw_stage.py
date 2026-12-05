import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
p=r.run("find /opt/testharness/runs/fw1cpu-stage -maxdepth 3 -type f -printf '%p %s\n' 2>/dev/null | sort | head -100",check=False,capture=True,timeout=20)
print(p.stdout)
r.close()
