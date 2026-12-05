import sys
from pathlib import Path
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
r.push(Path('verif/regress/remote/hyp8/hyp8_tb.cpp'),'/tmp/hyp8_tb_new.cpp')
compile_cmd=r'''cd /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/model && /opt/testharness/toolchains/gcc-16.2.0-znver4/bin/g++ -std=c++17 -fsyntax-only -DVL_DEBUG -I. -I/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip/runtime/include -I/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip/runtime/include/vltstd -I/opt/testharness/toolchains/spike -I/opt/testharness/toolchains/spike/include -I/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/source/corev_apu/tb -I/opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/source/corev_apu/tb/dpi -DG6LC_TB_OOO -DG6LC_TB_NCORES=1 -DG6LC_STORAMIC_CKPT_TB -march=native -DVL_SIMD_PREFER_512 -include /opt/testharness/runs/hyp8-integ-poshead-camref2-storamic-bopt5/output/source/verif/regress/remote/hyp8/g6lc_native_isa.h /tmp/hyp8_tb_new.cpp 2>&1 | tail -30; echo rc:${PIPESTATUS[0]}'''
p=r.run(compile_cmd,capture=True,check=False,timeout=180);print(p.stdout)
r.close()
