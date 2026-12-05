import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=['corev_apu/net/g6lc_net_legacy.sv','corev_apu/net/g6lc_net_mac_tx.sv','corev_apu/net/g6lc_net_frame_mux.sv','corev_apu/net/g6lc_net_rx_fork.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv','verif/regress/remote/hyp8/Flist.hyp8_sim']
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 for rel in files:
  src=Path('/mnt/e/cva6')/rel
  # Root net leaves are mirrored in the closure under the build-platform net directory.
  outrel=rel
  if rel.startswith('corev_apu/net/'):
   outrel='build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/'+Path(rel).name
  r.push(src,posixpath.join(base,outrel))
 for width,phy,tag in [('8','0','byte'),('64','4','wide')]:
  p=r.run(f'cd {base} && LOG=/tmp/netfinal-{tag}-lint.log NET_DATA_WIDTH={width} NET_PHY_MODE={phy} bash verif/net/run_soc_net_lint.sh >/tmp/netfinal-{tag}.out 2>&1; echo {tag}; cat /tmp/netfinal-{tag}.out; echo WIDTHDIAG; grep -aE "%Warning-(WIDTHTRUNC|WIDTHEXPAND)" /tmp/netfinal-{tag}-lint.log 2>/dev/null | grep -E "net/(g6lc_net|tb)|corev_apu/net" | head -12',capture=True,check=False,timeout=180)
  print(p.stdout[-4200:])
finally:r.close()
