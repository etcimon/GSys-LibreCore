import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitrngfix12-800 hyp8-bootwitness-camref-openwrtinitblj12-800 hyp8-bootwitness-camref-openwrtblshj12-500; do echo TAG:$t; grep -a -i random /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -4; done";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
