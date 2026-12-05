import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="python3 -m py_compile /tmp/autostop-diag.py; echo rc=$?; timeout 4 python3 -u /tmp/autostop-diag.py >/tmp/autostop-test.out 2>&1; echo timeoutrc=$?; cat /tmp/autostop-test.out; ps aux|grep autostop-diag|grep -v grep";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
