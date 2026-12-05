import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''D=/opt/testharness/runs/hyp8-net-firmware-4port/output/inputs/g6lc-hyp8-linux.dtb; echo NODES; for a in 30008000 30008200 30008400 30008600; do printf "$a "; fdtget -t s $D /soc/virtio_mmio@$a compatible 2>&1; printf "irq "; fdtget -t i $D /soc/virtio_mmio@$a interrupts 2>&1; done; echo HASH; sha256sum $D; grep -E 'netPorts|dtbSha256' /opt/testharness/runs/hyp8-net-firmware-4port/output/firmware-build.json | head -10'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
