import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="for t in hyp8-bootwitness-camref-openwrtblshj12-500 hyp8-bootwitness-camref-openwrtinitrngj12-800;do echo TAG:$t;grep -a -E 'Memory:|SLUB|clocksource|smp:|crng' /opt/testharness/runs/$t/output/uart.txt 2>/dev/null|tail -8;grep -a cycprog /opt/testharness/runs/$t/output/run-hyp8.log|tail -1;done";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
