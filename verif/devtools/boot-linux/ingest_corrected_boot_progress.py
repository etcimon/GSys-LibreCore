import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-openwrtinitxsstc12-800 2>&1|tail -2;python3 /opt/testharness/tracedb/ingest.py --db /opt/testharness/tracedb/hyp8-trace.sqlite --force hyp8-bootwitness-camref-canonical2500r 2>&1|tail -2';p=r.run(cmd,capture=True,check=False,timeout=120);print(p.stdout);r.close()
