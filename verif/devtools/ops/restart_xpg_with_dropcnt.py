import sys
from pathlib import Path
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th

TAG='hyp8-witness-l3pf4xpg'
SRC='/opt/testharness/src/closure-mc-l3pf4xpg'
RUN=f'/opt/testharness/runs/{TAG}'
rel='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_testharness.sv'
r=th.Remote(th.HOST); r.start_master()
try:
    # Stop only the xpg build we just launched; the two directed scan models are untouched.
    r.run("pkill -f 'closure-mc-l3pf4xp[g]' 2>/dev/null || true; sleep 1; echo STOPPED_XPG_BUILD", check=False, capture=True, timeout=20)
    r.push(Path(rel), f'{SRC}/{rel}')
    cmd=(f'chmod +x {RUN}/launch.sh; cd {RUN}; '
         './launch.sh >/dev/null 2>&1 </dev/null & echo $! > launch.pid; cat launch.pid')
    p=r.run(cmd,check=False,capture=True,timeout=20)
    print(p.stdout)
    if p.stderr: print('STDERR',p.stderr[-500:])
    q=r.run(f'pgrep -af "closure-mc-l3pf4xpg" | head -5',check=False,capture=True,timeout=20)
    print('PROCS',q.stdout)
finally:
    r.close()
