import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''P=/opt/testharness/runs/linux-payload-l1s2/payload.bin; echo STRINGS; grep -aEo 'virtio[_-]net|virtio-mmio|virtio_mmio|CONFIG_VIRTIO_NET' $P 2>/dev/null | sort | uniq -c | head; echo FWSTR; grep -aEo 'virtio[_-]net|virtio-mmio|virtio_mmio' /opt/testharness/runs/fw1cpu-openwrt-initblj12r2/output/fw_payload.elf 2>/dev/null | sort | uniq -c | head'''
p=r.run(cmd,capture=True,check=False,timeout=20);print(p.stdout);r.close()
