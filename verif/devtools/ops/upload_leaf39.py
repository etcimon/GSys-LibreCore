import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 for rel in ['build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/store_buffer.sv','verif/tb/core/run-stq-zicclsm-hyp8.sh','verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv','verif/tb/core/tb_g6lc_rvfi_n1n2_hyp8.sv','verif/tb/core/run-rvfi-n1n2-hyp8.sh']:
  local=Path('/mnt/e/cva6')/rel
  dst=posixpath.join(base,rel)
  r.run('mkdir -p '+posixpath.dirname(dst),capture=True,check=False,timeout=10)
  r.push(local,dst)
  print('pushed',rel)
finally:r.close()
