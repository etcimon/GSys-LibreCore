import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="ps aux | grep -E 'Variane_testharness|bootwatch_active|auto-ingest-active|autostop-diag' | grep -v grep";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
