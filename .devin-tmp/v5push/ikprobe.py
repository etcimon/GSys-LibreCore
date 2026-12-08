
import zlib
path = "/opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/platform/generic/firmware/fw_payload.elf"
data = open(path, "rb").read()
print("elf bytes", len(data))
# ikconfig magic: IKCFG_ST ... IKCFG_ED with gzip stream in between
st = data.find(b"IKCFG_ST")
ed = data.find(b"IKCFG_ED")
print("IKCFG_ST at", st, "ED at", ed)
if st >= 0 and ed > st:
    # the gzip stream starts after the magic+flags (8 bytes magic + 4 bytes size LE usually; scan for gzip magic 1f 8b)
    gz = data.find(bytes([0x1f, 0x8b]), st)
    if gz < 0 or gz > ed:
        # scan raw bytes
        for i in range(st, min(st + 64, len(data) - 2)):
            if data[i] == 0x1f and data[i+1] == 0x8b:
                gz = i; break
    print("gzip at", gz)
    if gz > 0:
        try:
            d = zlib.decompressobj(31)
            out = d.decompress(data[gz:], 4 * 1024 * 1024)
            txt = out.decode(errors="replace")
            keys = ["CONFIG_USB_XHCI_PLATFORM", "CONFIG_USB_XHCI_HCD", "CONFIG_USB_XHCI_PCI",
                    "CONFIG_PCI_HOST_GENERIC", "CONFIG_USB_SUPPORT", "CONFIG_USB_XHCI_DBGCAP",
                    "CONFIG_USB=y", "CONFIG_USB="]
            for line in txt.splitlines():
                for k in keys:
                    kk = k.rstrip("=y").rstrip("=")
                    if line.startswith(kk + "=") or line.startswith("# " + kk + " "):
                        print("HIT", line.strip())
        except Exception as e:
            print("decompress err", e)
else:
    print("no ikconfig embedded")
