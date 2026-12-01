import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="ps aux|grep -E 'bootwatch_active|auto-ingest-active|Variane_testharness'|grep -v grep;tail -5 /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblsh1m400/output/run-hyp8.log 2>/dev/null";p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
