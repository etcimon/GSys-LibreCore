import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 cmd="python3 - <<'R'\np='/opt/testharness/runs/watch_openwrt_boots.py'\ns=open(p).read()\ns=s.replace(\"cyc,ret,pc=(map(int,ms[-1].groups()[:2])+(ms[-1].group(3),)) if ms else (0,0,'0')\",\"cyc,ret,pc=(int(ms[-1].group(1)),int(ms[-1].group(2)),ms[-1].group(3)) if ms else (0,0,'0')\")\nopen(p,'w').write(s)\nR\npkill -f 'python3 /opt/testharness/runs/watch_openwrt_boots.py' 2>/dev/null; setsid -f python3 /opt/testharness/runs/watch_openwrt_boots.py >/opt/testharness/runs/watch_openwrt_boots.nohup 2>&1; sleep 1; ps -eo pid,stat,cmd | grep 'python3 /opt/testharness/runs/watch_openwrt_boots.py' | grep -v grep; cat /opt/testharness/runs/bootwatch-iqkill-openwrt.log | tail -5"
 p=r.run(cmd,check=False,capture=True,timeout=25)
 print(p.stdout); print(p.stderr[-300:])
finally:r.close()
