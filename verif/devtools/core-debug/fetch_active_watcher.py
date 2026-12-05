import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('sed -n "1,220p" /tmp/bootwatch_active.py 2>/dev/null;echo ---;sed -n "1,80p" /tmp/auto-ingest-active.sh 2>/dev/null',capture=True,check=False,timeout=10);print(p.stdout);r.close()
