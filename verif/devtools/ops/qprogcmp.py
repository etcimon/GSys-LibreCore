import re
import sys
sys.path.insert(0, 'verif/regress/remote')
import testharness_proxy as th
r = th.Remote(th.HOST)
r.start_master()
pat = re.compile(r'cyc=(\d+) hart=0 retired=(\d+) last_pc=([0-9a-f]+)')
for name in ['mc-directed-l3pf4-t1', 'mc-directed-wfifo-t1', 'mc-directed-l3pf4xpg-t1']:
    f = f'/opt/testharness/runs/{name}/output/mc_l3_stride_scan.log'
    cmd = f'test -f {f} && grep -a "gen_core\\[0\\]" {f} | grep cycprog | grep "hart=0 " | tail -12 || true'
    p = r.run(cmd, check=False, capture=True, timeout=30)
    rows = [(int(a), int(b), c) for a, b, c in pat.findall(p.stdout)]
    print('RUN', name, rows[-10:])
r.close()
