
import glob, os
cfgs = glob.glob("/opt/testharness/runs/hyp8-usbpcie-fw2/output/**/.config", recursive=True)
print("configs found:", len(cfgs))
keys = ["CONFIG_USB_XHCI_PLATFORM", "CONFIG_USB_XHCI_HCD", "CONFIG_USB_XHCI_PCI",
        "CONFIG_PCI_HOST_GENERIC", "CONFIG_USB_SUPPORT", "CONFIG_USB_XHCI_HCD_PLATFORM"]
for c in cfgs[:6]:
    interesting = [k for k in keys]
    hits = []
    try:
        for line in open(c, errors="replace"):
            for k in keys:
                if line.startswith(k + "=") or line.startswith("# " + k + " "):
                    hits.append(line.strip())
    except Exception as e:
        hits.append("err " + str(e))
    if hits:
        print("---", c.replace("/opt/testharness/runs/hyp8-usbpcie-fw2/output/", ""))
        for h in hits:
            print("  ", h)
