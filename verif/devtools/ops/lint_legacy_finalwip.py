import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=['corev_apu/net/g6lc_net_legacy.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_legacy.sv','corev_apu/net/g6lc_net_rx_fork.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_rx_fork.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv','verif/regress/remote/hyp8/Flist.hyp8_sim']
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 for rel in files:r.push(Path('/mnt/e/cva6')/rel,posixpath.join(base,rel))
 p=r.run(f'cd {base} && LOG=/tmp/legacy-finalwip-lint.log NET_DATA_WIDTH=8 NET_PHY_MODE=0 bash verif/net/run_soc_net_lint.sh >/tmp/lfw.out 2>&1; cat /tmp/lfw.out; echo WIDTH; grep -aE "%Warning-(WIDTHTRUNC|WIDTHEXPAND)" /tmp/legacy-finalwip-lint.log 2>/dev/null | grep -E "legacy|frame_mux|soc_ep|axi_slave32|rx_fork" | head -20',capture=True,check=False,timeout=180)
 print(p.stdout[-3500:])
finally:r.close()
