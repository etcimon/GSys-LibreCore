import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=[
 'build-platform/workspace/hyp/hyp_redesign_core_8fo4/core/store_buffer.sv',
 'verif/tb/core/tb_g6lc_stq_zicclsm_hyp8.sv',
 'verif/tb/core/run-stq-zicclsm-hyp8.sh',
]
base='/opt/testharness/runs/hyp8-net-netboot36b-f14cancel-pgo-build/output/source'
r=th.Remote(th.HOST)
r.start_master()
try:
 for f in files:
  r.run(f'mkdir -p {base}/{str(Path(f).parent).replace(chr(92),"/")}',capture=True,check=True,timeout=10)
  r.push(Path('/mnt/e/cva6')/f,f'{base}/{f}')
 print('pushed')
finally:
 r.close()
