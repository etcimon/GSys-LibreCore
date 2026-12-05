import sys
sys.path.insert(0,'verif/regress/remote')
import testharness_proxy as th
r=th.Remote(th.HOST);r.start_master()
cmd='''ls -la /opt/testharness/runs/linux-payload-l1s2 2>/dev/null | head -40
printf "config refs\n"
grep -aE "CONFIG_VIRTIO_MMIO|CONFIG_VIRTIO_NET" /opt/testharness/runs/linux-payload-l1s2/*config* /opt/testharness/runs/linux-payload-l1s2/.*config* 2>/dev/null | head -20
printf "strings config evidence\n"
for x in /opt/testharness/runs/linux-payload-l1s2/payload.bin /opt/testharness/runs/linux-payload-l1s2/vmlinux /opt/testharness/runs/linux-payload-l1s2/Image; do test -f "$x" && echo "--$x" && strings "$x" 2>/dev/null | grep -E "virtio_mmio|virtio_net|virtio-mmio" | head -8; done
'''
p=r.run(cmd,capture=True,check=False,timeout=30);print(p.stdout);r.close()
