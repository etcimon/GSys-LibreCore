import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd='for t in hyp8-bootwitness-camref-canonical2500r hyp8-bootwitness-camref-openwrtinitxsstc12-800;do echo ===$t;grep -aE "smp: Brought|sstc extension|riscv-timer|SLUB:|Memory:|clocksource" /opt/testharness/runs/$t/output/uart.txt 2>/dev/null | tail -10;done';p=r.run(cmd,capture=True,check=False,timeout=10);print(p.stdout);r.close()
