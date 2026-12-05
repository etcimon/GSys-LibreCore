import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p=r.run("ps -eo pid,stat,etime,cmd | grep 'python3 /opt/testharness/runs/watch_openwrt_boots.py' | grep -v grep; echo LOG; cat /opt/testharness/runs/bootwatch-iqkill-openwrt.log 2>/dev/null | tail -20; echo NOHUP; cat /opt/testharness/runs/watch_openwrt_boots.nohup 2>/dev/null | tail -10",check=False,capture=True,timeout=20)
 print(p.stdout)
finally:r.close()
