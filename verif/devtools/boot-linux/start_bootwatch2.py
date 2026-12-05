import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 r.run("pkill -f 'python3 /opt/testharness/runs/[w]atch_openwrt_boots.py' 2>/dev/null || true",check=False,capture=True,timeout=10)
 p=r.run("setsid -f python3 /opt/testharness/runs/watch_openwrt_boots.py >/opt/testharness/runs/watch_openwrt_boots.nohup 2>&1; sleep 1; ps -eo pid,stat,cmd|grep python3|grep watch_openwrt|grep -v grep; tail -8 /opt/testharness/runs/bootwatch-iqkill-openwrt.log",check=False,capture=True,timeout=20)
 print(p.stdout); print(p.stderr[-200:])
finally:r.close()
