import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''base=/opt/testharness/runs/hyp8-net-netboot3-pgo-build/data/hyp8-net-closure-netboot3
for f in build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu/net/g6lc_net_axi_slave32.sv verif/tests/custom/hyp8_net_virtio_loopback_asm.S; do echo ---$f; sha256sum $base/$f 2>/dev/null; grep -n "axi_rdsel32\|Linux reads virtio-net config" $base/$f 2>/dev/null | head -2; done
ls -l /opt/testharness/runs/hyp8-net-netboot3-pgo-build/output/model/Variane_testharness 2>/dev/null || true'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
