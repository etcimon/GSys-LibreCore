import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST); r.start_master()
try:
 p='/opt/testharness/src/closure-mc-hitmax-l2pfevict-l3d8q0/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/l2_cache/g6lc_l2_top.sv'
 r.pull(p,Path('.devin-tmp/g6lc_l2_top.hitmax_closure.sv'))
 print('pulled')
finally:r.close()
