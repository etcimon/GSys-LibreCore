
import glob, os
# how was the witness fw2 kernel produced? search for build scripts referencing it
hits = []
for pat in ["/opt/testharness/smt2pkg/*/build*fw2*", "/opt/testharness/runs/hyp8-usbpcie-fw2/scripts/*",
            "/opt/testharness/smt2pkg/*linux*", "/opt/testharness/linux*"]:
    hits.extend(glob.glob(pat))
for h in sorted(hits)[:12]:
    print("HIT", h)
# broad linux source tree search (one level of common spots)
for d in ["/opt/testharness", "/opt", "/home/ubuntu", "/srv", "/tmp"]:
    for e in sorted(glob.glob(d + "/lin*") + glob.glob(d + "/*buildroot*"))[:6]:
        print("TREE?", e)
# does the remote have network? test quickly
import subprocess as sp
r = sp.run(["bash", "-c", "timeout 8 curl -sI https://cdn.kernel.org/pub/linux/kernel/v6.x/linux-6.6.93.tar.xz 2>&1 | head -3"], capture_output=True, text=True)
print("NETTEST", (r.stdout + r.stderr)[:200].replace(chr(10), " "))
# disk space
r = sp.run(["df", "-h", "/opt"], capture_output=True, text=True)
print("DF", r.stdout.splitlines()[-1] if r.stdout else "?")
