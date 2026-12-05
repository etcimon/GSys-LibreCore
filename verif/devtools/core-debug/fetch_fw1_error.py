import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
p=r.run('R=/opt/testharness/runs/hyp8-net-firmware-1port-check; find $R -maxdepth 2 -type f -name "*.log" -o -name stderr.txt -o -name stdout.txt 2>/dev/null | head; echo OUT; tail -80 $R/output/build_boot_firmware.log 2>/dev/null; echo PY; tail -60 $R/py-runner.log 2>/dev/null; echo JSON; cat $R/output/firmware-build.json 2>/dev/null | tail -30',capture=True,check=False,timeout=15);print(p.stdout);r.close()
