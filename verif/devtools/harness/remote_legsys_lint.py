import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=['corev_apu/net/g6lc_net_crc32.sv','corev_apu/net/g6lc_net_loopback.sv','corev_apu/net/g6lc_net_frame_mux.sv','corev_apu/net/g6lc_net_rx_fork.sv','corev_apu/net/g6lc_net_mac_tx.sv','corev_apu/net/g6lc_net_mac_rx.sv','corev_apu/net/g6lc_net_legacy.sv','.devin-tmp/tb_legsys_debug.sv']
r=th.Remote(th.HOST);r.start_master()
try:
 base='/tmp/legsyslint'
 r.run('mkdir -p '+base,capture=True,check=False,timeout=10)
 for f in files:r.push(Path('/mnt/e/cva6')/f,base+'/'+Path(f).name)
 vlt='/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator'
 cmd='cd '+base+' && '+vlt+' --lint-only --timing -Wno-fatal --top-module tb_g6lc_net_legacy_system_loopback '+' '.join(Path(f).name for f in files)+' >lint.out 2>&1; echo rc=$?; cat lint.out'
 p=r.run(cmd,capture=True,check=False,timeout=30)
 print(p.stdout[-8000:])
finally:r.close()
