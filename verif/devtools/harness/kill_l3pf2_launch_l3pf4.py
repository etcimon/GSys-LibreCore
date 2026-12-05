import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
cmd=r"""pkill -f '/opt/testharness/runs/hyp8-witness-l3pf2' 2>/dev/null
pkill -f 'closure-mc-l3pf2' 2>/dev/null
sleep 1
echo remaining
ps -eo pid,args | grep -E 'hyp8-witness-l3pf2|closure-mc-l3pf2' | grep -v grep | head -5 || true
echo launch
chmod +x /opt/testharness/runs/hyp8-witness-l3pf4/launch.sh
cd /opt/testharness/runs/hyp8-witness-l3pf4
nohup ./launch.sh >/dev/null 2>&1 &
echo L3PF4_LAUNCH_PID=$!"""
p=r.run(cmd,check=False,capture=True,timeout=30)
print(p.stdout)
if p.stderr: print('STDERR',p.stderr[-300:])
r.close()
