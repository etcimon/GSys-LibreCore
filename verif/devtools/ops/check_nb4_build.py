import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''base=/opt/testharness/runs/hyp8-net-netboot4-pgo-build
f=$base/data/hyp8-net-closure-netboot3/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_virtio_mmio.sv
echo FEATURE; test -f $f && grep -n DeviceFeatures $f | head -1 || echo not-uploaded-yet
echo LINTERR; grep -c "%Error" $base/output/lint-scalar.log $base/output/lint-smt2.log 2>/dev/null || true
echo BUILD; tail -8 $base/output/model/build.log 2>/dev/null || tail-8 $base/output/build-harness.log 2>/dev/null || true
echo POST; cat /opt/testharness/runs/netboot4-postbuild.log 2>/dev/null || true'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
