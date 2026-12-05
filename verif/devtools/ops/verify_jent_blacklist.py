import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master();cmd="for f in /opt/testharness/runs/fw1cpu-openwrt-initblj12/output/fw_payload.elf /opt/testharness/runs/fw1cpu-openwrt-blshj12/output/fw_payload.elf; do echo FILE:$f; grep -a -o 'initcall_blacklist=[^\" ]*' $f | head -1 | grep -o 'jent_mod_init' | wc -l; done";p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
