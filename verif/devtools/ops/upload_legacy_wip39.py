import sys,posixpath
from pathlib import Path
sys.path.insert(0,'/mnt/e/cva6/verif/regress/remote')
import testharness_proxy as th
files=[
('corev_apu/net/g6lc_net_axi_slave32.sv','corev_apu/net/g6lc_net_axi_slave32.sv'),
('corev_apu/net/g6lc_net_legacy32.sv','corev_apu/net/g6lc_net_legacy32.sv'),
('corev_apu/net/g6lc_net_frame_mux.sv','corev_apu/net/g6lc_net_frame_mux.sv'),
('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_axi_slave32.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_axi_slave32.sv'),
('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_legacy32.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_legacy32.sv'),
('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_frame_mux.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_frame_mux.sv'),
('build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv','build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_soc_ep.sv'),
('verif/regress/remote/hyp8/Flist.hyp8_sim','verif/regress/remote/hyp8/Flist.hyp8_sim'),
]
r=th.Remote(th.HOST);r.start_master()
try:
 base='/opt/testharness/runs/hyp8-net-netboot39-rvficpl-pgo-build/output/source'
 for local,rel in files:
  r.run('mkdir -p '+posixpath.dirname(posixpath.join(base,rel)),capture=True,check=False,timeout=10)
  r.push(Path('/mnt/e/cva6')/local,posixpath.join(base,rel)); print('pushed',rel)
 cmd=f'cd {base} && LOG=/tmp/legacy-byte-lint.log NET_DATA_WIDTH=8 NET_PHY_MODE=0 bash verif/net/run_soc_net_lint.sh >/tmp/legacy-byte-lint.out 2>&1; rc=$?; echo outer_rc=$rc; cat /tmp/legacy-byte-lint.out; echo ERRORS; grep -a "%Error" /tmp/legacy-byte-lint.log 2>/dev/null | head -30'
 p=r.run(cmd,capture=True,check=False,timeout=180)
 print(p.stdout[-6000:]); print('stderr',p.stderr[-300:])
finally:r.close()
