import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();tags=['hyp8-bootwitness-camref-openwrtblshzfast500','hyp8-bootwitness-camref-openwrtinitzfast800','hyp8-bootwitness-camref-openwrtinitzlog8-800','hyp8-bootwitness-camref-canonical2500r']
for t in tags:
 p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force '+t+' 2>&1|tail -2',capture=True,check=False,timeout=60);print(t);print(p.stdout)
r.close()
