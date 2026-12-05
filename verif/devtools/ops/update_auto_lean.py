import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="sed -i 's/hyp8-bootwitness-camref-openwrtfastuartsh12m300 /hyp8-bootwitness-camref-openwrtfastuartsh12m300 hyp8-bootwitness-camref-openwrtleansh300 /' /tmp/auto-ingest-active.sh;sed -i \"s/'hyp8-bootwitness-camref-openwrtfastuartsh12m300'/'hyp8-bootwitness-camref-openwrtfastuartsh12m300','hyp8-bootwitness-camref-openwrtleansh300'/\" /tmp/bootwatch_active.py;pkill -f '/tmp/auto-ingest-active.sh' 2>/dev/null || true;pkill -f bootwatch_active.py 2>/dev/null || true;nohup /tmp/auto-ingest-active.sh >/tmp/auto-ingest-active.log 2>&1 & echo INGEST=$!;nohup python3 /tmp/bootwatch_active.py >/tmp/bootwatch_active.nohup 2>&1 & echo WATCH=$!"
p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
