
path = "/opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf"
data = open(path, "rb").read()
tests = [b"generic-xhci", b"xhci-platform", b"marvell,armada-375-xhci", b"brcm,xhci-brcm-v2",
         b"xhci-hcd", b"usb_xhci", b"armada-38"]
for pat in tests:
    offs = []
    start = 0
    while True:
        i = data.find(pat, start)
        if i < 0 or len(offs) >= 5:
            break
        offs.append(hex(i))
        start = i + 1
    print("%-26s count=%d at %s" % (pat.decode(), data.count(pat), " ".join(offs) if offs else "-"))
# context around xhci-hcd hit at 0xf5d6b8
i = data.find(b"xhci-hcd")
ctx = data[i-40:i+80]
print("context around xhci-hcd:", " ".join("%02x" % b for b in ctx[:48]))
print("ascii:", "".join(chr(b) if 32 <= b < 127 else "." for b in ctx))
