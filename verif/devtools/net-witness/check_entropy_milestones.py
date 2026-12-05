import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd="grep -a -E 'crng|random:|Memory:|SLUB|clocksource' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtinitrngj12-800/output/uart.txt 2>/dev/null | tail -15; echo BLM; grep -a -E 'Memory:|SLUB|clocksource|crng|random:' /opt/testharness/runs/hyp8-bootwitness-camref-openwrtblshj12-500/output/uart.txt 2>/dev/null | tail -12"
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
