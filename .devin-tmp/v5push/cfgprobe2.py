
import glob
cfgs = glob.glob("/opt/testharness/runs/hyp8-usbpcie-fw2/output/**/.config", recursive=True)
for c in cfgs:
    print("CFG", c.replace("/opt/testharness/runs/hyp8-usbpcie-fw2/output/", ""))
# also look for kernel build dirs
import os
for d in glob.glob("/opt/testharness/runs/hyp8-usbpcie-fw2/output/build-linux-scalar/*"):
    print("SCALAR", d.split("/")[-1] if not os.path.isdir(d) else d.split("/")[-1] + "/")
