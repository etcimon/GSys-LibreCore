
import glob, os
# find kernel trees / images / configs anywhere reasonable
hits = []
for pat in ["/opt/testharness/linux*/.config", "/opt/testharness/*/linux*/.config",
            "/opt/testharness/repos/linux*/.config", "/opt/linux*/.config",
            "/opt/testharness/runs/*/linux-build*/.config", "/opt/testharness/smt2pkg/*/linux*"]:
    hits.extend(glob.glob(pat))
for h in sorted(set(hits))[:10]:
    print("KCFG", h)
# kernel images named Image
imgs = []
for pat in ["/opt/testharness/runs/hyp8-usbpcie-fw2/**/*.config", "/opt/testharness/smt2pkg/**/Image"]:
    imgs.extend(glob.glob(pat, recursive=True))
for h in sorted(set(imgs))[:8]:
    print("IMG", h)
# fw payload build script may reveal kernel origin
for p in glob.glob("/opt/testharness/smt2pkg/netboot-usbprobe*/build_fw*.sh"):
    print("FWSCRIPT", p)
