P=/opt/testharness/runs/linux-payload-l1s2/payload.bin
ls -l $P
echo STRINGS_VIRTIO
strings $P 2>/dev/null | grep -E 'virtio_net|virtio-mmio|virtio_mmio|CONFIG_VIRTIO_NET|CONFIG_VIRTIO_MMIO' | head -50
echo IKCONFIG_TOOLS
which extract-ikconfig 2>/dev/null || true
ls /usr/src/linux-headers-*/scripts/extract-ikconfig 2>/dev/null | head -2 || true
echo PAYLOAD_FILES
ls -la /opt/testharness/runs/linux-payload-l1s2 2>/dev/null | head -40
find /opt/testharness/runs/linux-payload-l1s2 -maxdepth 2 -type f 2>/dev/null | head -40
