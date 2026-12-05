import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="ps aux|grep -E 'autostop-diag|bootwatch_active|auto-ingest-active'|grep -v grep; echo LOG; tail -5 /opt/testharness/runs/autostop-diag.log 2>/dev/null; echo NOHUP; tail -5 /tmp/autostop-diag.py.nohup 2>/dev/null";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
