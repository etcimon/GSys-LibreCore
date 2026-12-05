import sys
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=['g6lc_net_crc32.sv','g6lc_net_loopback.sv','g6lc_net_frame_mux.sv','g6lc_net_rx_fork.sv','g6lc_net_mac_tx.sv','g6lc_net_mac_rx.sv','g6lc_net_legacy.sv','tb_legsys_debug.sv']
r=th.Remote(th.HOST);r.start_master()
try:
 base='/tmp/legsyslint'
 vlt='/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/bin/verilator'
 cmd='cd '+base+' && '+vlt+' --binary --timing -Wno-fatal --top-module tb_g6lc_net_legacy_system_loopback '+' '.join(files)+' >build.out 2>&1; echo build_rc=$?; tail -15 build.out; if test -x obj_dir/Vtb_g6lc_net_legacy_system_loopback; then timeout 10 obj_dir/Vtb_g6lc_net_legacy_system_loopback >sim.out 2>&1; echo sim_rc=$?; tail -40 sim.out; fi'
 p=r.run(cmd,capture=True,check=False,timeout=90)
 print(p.stdout[-7000:])
finally:r.close()
