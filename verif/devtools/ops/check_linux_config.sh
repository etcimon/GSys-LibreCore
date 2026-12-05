echo CONFIGS
find /opt/testharness/runs/hyp8-net-coherent-firmware2 -name .config -o -name config 2>/dev/null | head -20
echo VIRTIOCFG
grep -R -h -E '^CONFIG_VIRTIO(_NET|_MMIO)?=' /opt/testharness/runs/hyp8-net-coherent-firmware2 2>/dev/null | sort | uniq | head -30
echo DTBPROOF
find /opt/testharness/runs/hyp8-net-coherent-firmware2 -name '*.dtb' 2>/dev/null | head -5
