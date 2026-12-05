import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=['g6lc_net_txq.sv','g6lc_net_rxq.sv','g6lc_net_mac_rx64.sv','g6lc_net_port_mem_arb.sv','g6lc_net_virtio_switch64.sv','g6lc_net_pcs64_blocklock.sv','g6lc_net_rx_csum16x8.sv','g6lc_net_packet_ram.sv','g6lc_net_mac_tx64.sv','g6lc_net_pcs64_gearbox_rx.sv','g6lc_net_pkg.sv']
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 for f in files:
  for prefix in ['corev_apu/net','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net']:
   rel=prefix+'/'+f
   r.run("mkdir -p "+posixpath.dirname(posixpath.join(base,rel)),capture=True,check=False,timeout=10)
   r.push(Path('/mnt/e/cva6')/rel,posixpath.join(base,rel))
   print('pushed',rel)
finally:r.close()
