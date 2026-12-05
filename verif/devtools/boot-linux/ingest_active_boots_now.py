import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
for tag in ['hyp8-bootwitness-camref-openwrtblshj12-500','hyp8-bootwitness-camref-openwrtinitrngj12-800','hyp8-bootwitness-camref-canonical2500r']:
 p=r.run('python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force '+tag+' 2>&1 | tail -3',capture=True,check=False,timeout=90);print(p.stdout)
r.close()
