import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 for rel in ['corev_apu/net/g6lc_net_legacy.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_legacy.sv']:
  r.push(Path('/mnt/e/cva6')/rel,posixpath.join(base,rel))
 p=r.run(f'cd {base} && LOG=/tmp/legacy-widthfix-lint.log NET_DATA_WIDTH=8 NET_PHY_MODE=0 bash verif/net/run_soc_net_lint.sh >/tmp/lw.out 2>&1; cat /tmp/lw.out; echo NEWWIDTH; grep -aE "%Warning-(WIDTHTRUNC|WIDTHEXPAND)" /tmp/legacy-widthfix-lint.log 2>/dev/null | grep -E "legacy|frame_mux|soc_ep|axi_slave32" | head -20',capture=True,check=False,timeout=180)
 print(p.stdout[-3500:])
finally:r.close()
