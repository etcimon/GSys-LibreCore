import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=['build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/src/g6lc_soc.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/tb/g6lc_peripherals.sv','verif/regress/remote/hyp8/Flist.hyp8_sim']
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 for rel in files:r.push(Path('/mnt/e/cva6')/rel,posixpath.join(base,rel))
 for width,phy,tag in [('8','0','byte'),('64','4','wide')]:
  p=r.run(f'cd {base} && LOG=/tmp/irq-{tag}-lint.log NET_DATA_WIDTH={width} NET_PHY_MODE={phy} bash verif/net/run_soc_net_lint.sh >/tmp/irq-{tag}.out 2>&1; echo {tag}; cat /tmp/irq-{tag}.out; grep -a "%Error" /tmp/irq-{tag}-lint.log 2>/dev/null | head -8',capture=True,check=False,timeout=180)
  print(p.stdout[-3500:])
finally:r.close()
