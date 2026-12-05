import sys
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot44-rxdrain-pgo-build/output/source'
 local_root='/mnt/e/cva6'
 for rel in ['build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/third_party/core/g6lc_rvfi.sv','verif/tb/core/tb_g6lc_rvfi_n1n2_hyp8.sv','verif/tb/core/run-rvfi-n1n2-hyp8.sh']:
  from pathlib import Path
  r.push(Path(local_root)/rel,base+'/'+rel)
 cmd=f'cd {base} && export PATH=/opt/testharness/toolchains/verilator-v5.008/bin:$PATH && export VERILATOR_MAKE_ROOT=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/share/verilator && env -u VERILATOR_ROOT RVFI_N1N2_HYP8_OUT=/tmp/rvfi-n1n2-final bash verif/tb/core/run-rvfi-n1n2-hyp8.sh'
 p=r.run(cmd,capture=True,check=False,timeout=240)
 print('rc',p.returncode)
 print(p.stdout[-6000:])
 print(p.stderr[-1200:])
finally:r.close()
