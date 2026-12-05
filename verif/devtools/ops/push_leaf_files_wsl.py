import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
base='/opt/testharness/runs/hyp8-net-netboot38-flushsurv-pgo-build/output/source'
files=[
 ('/mnt/e/cva6/verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv',base+'/verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv'),
 ('/mnt/e/cva6/verif/tb/core/run-stq-zicclsm-hyp8.sh',base+'/verif/tb/core/run-stq-zicclsm-hyp8.sh'),
 ('/mnt/e/cva6/verif/tb/core/tb_g6lc_rvfi_n1n2_hyp8.sv',base+'/verif/tb/core/tb_g6lc_rvfi_n1n2_hyp8.sv'),
 ('/mnt/e/cva6/verif/tb/core/run-rvfi-n1n2-hyp8.sh',base+'/verif/tb/core/run-rvfi-n1n2-hyp8.sh'),
]
r=th.Remote(th.HOST); r.start_master()
try:
 for local,remote in files:
  r.run('mkdir -p '+str(Path(remote).parent))
  r.push(Path(local),remote)
  print('pushed',remote)
finally:r.close()
