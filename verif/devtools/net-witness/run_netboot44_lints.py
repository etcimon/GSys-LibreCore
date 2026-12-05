import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot44-rxdrain-pgo-build/output/source'
 rel='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_axi_slave32.sv'
 r.push(Path('/mnt/e/cva6/'+rel),base+'/'+rel)
 script=base+'/verif/net/run_soc_net_lint.sh'
 cmd=(f'chmod +x {script}; '
      f'if test -f /opt/testharness/runs/netboot44-lint-byte.pid && kill -0 $(cat /opt/testharness/runs/netboot44-lint-byte.pid) 2>/dev/null; then echo lint_byte_running; else SRC={base} LOG=/opt/testharness/runs/netboot44-lint-byte.log NET_DATA_WIDTH=8 NET_PHY_MODE=0 nohup bash {script} >/opt/testharness/runs/netboot44-lint-byte.out 2>&1 </dev/null & echo $! >/opt/testharness/runs/netboot44-lint-byte.pid; echo lint_byte_started; fi; '
      f'if test -f /opt/testharness/runs/netboot44-lint-wide.pid && kill -0 $(cat /opt/testharness/runs/netboot44-lint-wide.pid) 2>/dev/null; then echo lint_wide_running; else SRC={base} LOG=/opt/testharness/runs/netboot44-lint-wide.log NET_DATA_WIDTH=64 NET_PHY_MODE=4 nohup bash {script} >/opt/testharness/runs/netboot44-lint-wide.out 2>&1 </dev/null & echo $! >/opt/testharness/runs/netboot44-lint-wide.pid; echo lint_wide_started; fi')
 p=r.run(cmd,capture=True,check=False,timeout=10)
 print(p.stdout,p.stderr)
finally:r.close()
