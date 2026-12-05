import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 cmd="pkill -f 'python3 /opt/testharness/runs/[w]atch_openwrt_boots.py' 2>/dev/null; setsid -f python3 /opt/testharness/runs/watch_openwrt_boots.py >/opt/testharness/runs/watch_openwrt_boots.nohup 2>&1; sleep 1; ps -eo pid,stat,cmd|grep 'python3 /opt/testharness/runs/watch_openwrt_boots.py'|grep -v grep; tail -5 /opt/testharness/runs/bootwatch-iqkill-openwrt.log 2>/dev/null"
 p=r.run(cmd,check=False,capture=True,timeout=20); print(p.stdout); print(p.stderr[-200:])
finally:r.close()
