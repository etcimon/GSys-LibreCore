
path = "/opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf"
data = open(path, "rb").read()
tests = [
    (b"xHCI Host Controller", "xhci-hcd probe message (core driver compiled in)"),
    (b"No Extended Capability registers", "xhci setup_port_arrays error path"),
    (b"xhci-hcd", "xhci platform device name"),
    (b"generic-xhci", "generic-xhci compatible (dtb OR driver)"),
    (b"pci-host-ecam-generic", "pci ecam compatible (dtb OR driver)"),
    (b"pci-host-generic", "pci host driver name"),
    (b"PCI host bridge", "pci host bridge message"),
    (b"usbcore", "usbcore string"),
    (b"RISC-V", "riscv image magic marker"),
]
for pat, desc in tests:
    cnt = data.count(pat)
    first = data.find(pat)
    print("%-32s count=%-3d first=%s  %s" % (pat.decode(errors="replace"), cnt, hex(first) if first >= 0 else "-", desc))
# check compression: look for gzip/zstd/lz4 magic clusters
import collections
gz = data.count(bytes([0x1f, 0x8b, 0x08]))
print("gzip magic count", gz)
zstd = data.count(bytes([0x28, 0xb5, 0x2f, 0xfd]))
print("zstd magic count", zstd)
