import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 r.run('mkdir -p '+base+'/verif/net',capture=True,check=False,timeout=10)
 r.push(Path('/mnt/e/cva6/verif/net/run_soc_net_lint.sh'),base+'/verif/net/run_soc_net_lint.sh')
 cmd=f'cd {base} && bash verif/net/run_soc_net_lint.sh > /tmp/widthlint.out 2>&1; rc=$?; echo lint_outer_rc=$rc; cat /tmp/widthlint.out; echo NETWIDTH_COUNT=$(grep -a "%Warning-WIDTH" /tmp/g6lc-soc-net-lint.log 2>/dev/null | grep -c "corev_apu/net/"); grep -a "%Warning-WIDTH" /tmp/g6lc-soc-net-lint.log 2>/dev/null | grep "corev_apu/net/" | head -20'
 p=r.run(cmd,capture=True,check=False,timeout=300)
 print(p.stdout[-5000:]); print('stderr',p.stderr[-200:])
finally:r.close()
