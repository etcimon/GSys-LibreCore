import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="grep -a -n bootargs /opt/testharness/smt2pkg/lean/g6lc-hyp8-blshj12.dts; grep -a -o 'jent_mod_init' /opt/testharness/smt2pkg/lean/g6lc-hyp8-blshj12.dtb | wc -l; grep -a -o 'jent_mod_init' /opt/testharness/runs/fw1cpu-openwrt-blshj12/output/fw_payload.elf | wc -l";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
