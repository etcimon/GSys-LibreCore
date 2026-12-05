import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''ls -ld /opt/testharness/runs/fw1cpu-openwrt* 2>/dev/null | tail -10; for R in /opt/testharness/runs/fw1cpu-openwrt-initblj12r2 /opt/testharness/runs/fw1cpu-stage; do echo ===$R; find $R -maxdepth 3 -type f -printf '%p %s\n' 2>/dev/null | grep -E 'payload|dtb|fw_payload|firmware-build' | head -30; done'''
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
