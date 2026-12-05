import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();p=r.run('grep -E "stallcensus|census|cycprog" /opt/testharness/runs/hyp8-bootwitness-camref-canonical2500r/output/run-hyp8.log 2>/dev/null | tail -30',capture=True,check=False,timeout=10);print(p.stdout[-9000:]);r.close()
