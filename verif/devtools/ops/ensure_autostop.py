import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='pgrep -af autostop-diag.py || true; python3 -m py_compile /tmp/autostop-diag.py && echo AUTOSTOP_VALID; nohup python3 /tmp/autostop-diag.py >/tmp/autostop-diag.out 2>&1 </dev/null & echo AUTOSTOP_PID:$!; sleep 1; pgrep -af autostop-diag.py || true'
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
