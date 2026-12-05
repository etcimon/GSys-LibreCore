import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd='cd /opt/testharness/runs/hyp8-witness-l3pf4 && nohup ./launch.sh >/dev/null 2>&1 & sleep 1; pgrep -af closure-mc-l3pf4 | head -2'
p=r.run(cmd,check=False,capture=True,timeout=20)
print(p.stdout[-1600:])
if p.stderr: print('STDERR',p.stderr[-300:])
r.close()
