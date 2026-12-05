import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 p=r.run("grep -n 'cyc,ret' /opt/testharness/runs/watch_openwrt_boots.py; ps -eo pid,stat,cmd|grep python3|grep watch_openwrt|grep -v grep; ls -l /opt/testharness/runs/bootwatch-iqkill-openwrt.log /opt/testharness/runs/watch_openwrt_boots.nohup 2>&1; cat /opt/testharness/runs/watch_openwrt_boots.nohup 2>/dev/null|tail -10",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
