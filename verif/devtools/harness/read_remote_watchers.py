import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
for f in ['/tmp/bootwatch_active.py','/tmp/auto-ingest-active.sh','/opt/testharness/runs/watch_openwrt_boots.py']:
 print('---',f)
 p=r.run('sed -n "1,240p" '+f,capture=True,check=False,timeout=20)
 print(p.stdout[:12000])
r.close()
