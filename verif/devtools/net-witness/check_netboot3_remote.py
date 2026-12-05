import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''base=/opt/testharness/runs/hyp8-net-netboot3-pgo-build
f=$base/data/hyp8-net-closure-netboot3/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_mmio.sv
if test -f "$f"; then sha256sum "$f"; grep -n "DeviceFeatures" "$f" | head -1; else echo no-remote-file; find $base/data -maxdepth 2 -type f 2>/dev/null | head; fi
ls -l $base/output 2>/dev/null | head; echo LINTERR; grep -c "%Error" $base/output/lint-scalar.log $base/output/lint-smt2.log 2>/dev/null; echo BUILD; tail -35 $base/output/build-harness.log 2>/dev/null 2>/dev/null'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
