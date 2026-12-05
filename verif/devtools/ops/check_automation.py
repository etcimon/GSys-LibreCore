import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('ps -eo pid,etime,args | grep -E "bootwatch|auto-ingest" | grep -v grep',capture=True,check=False,timeout=10);print(p.stdout);r.close()
