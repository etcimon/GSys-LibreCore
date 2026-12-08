
import os
for img in ["/opt/testharness/smt2pkg/netboot-usbbm/Image-netboot-usbprobe1",
            "/opt/testharness/smt2pkg/netboot-usbbm/Image-netboot-usbprobe2"]:
    if not os.path.exists(img):
        print("missing", img); continue
    data = open(img, "rb").read()
    print(img.split("/")[-1], "bytes", len(data))
    for pat in [b"generic-xhci", b"xhci-platform", b"xhci-hcd", b"pci-host-generic", b"pci-host-ecam-generic"]:
        print("  %-24s count=%d" % (pat.decode(), data.count(pat)))
