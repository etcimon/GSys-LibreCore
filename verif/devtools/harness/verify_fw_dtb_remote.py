import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''D=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/inputs/g6lc-hyp8-linux.dtb; fdtget -t s $D /soc/virtio_mmio@30008000 compatible 2>&1; fdtget -t x $D /soc/virtio_mmio@30008000 reg 2>&1; fdtget -t i $D /soc/virtio_mmio@30008000 interrupts 2>&1'''
p=r.run(cmd,capture=True,check=False,timeout=15);print(p.stdout);r.close()
