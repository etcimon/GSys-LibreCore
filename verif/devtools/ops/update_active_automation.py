import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="sed -i 's/hyp8-bootwitness-camref-openwrtfastuartsh400 /hyp8-bootwitness-camref-openwrtfastuartsh400 hyp8-bootwitness-camref-openwrtfastuartsh12m300 /' /tmp/auto-ingest-active.sh 2>/dev/null || true;sed -i \"s/'hyp8-bootwitness-camref-openwrtfastuartsh400'/'hyp8-bootwitness-camref-openwrtfastuartsh400','hyp8-bootwitness-camref-openwrtfastuartsh12m300'/\" /tmp/bootwatch_active.py 2>/dev/null || true;ps -eo pid,args|grep -E 'fw1cpu-openwrt-fastuartsh12m|bootwatch_active|auto-ingest-active'|grep -v grep"
p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
