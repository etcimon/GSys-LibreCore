# remote installer: copies uploaded rtl payloads into the hyp8 workspace
# tree of the synced repo, sha256-verified. Runs under the proxy py runner;
# payloads land next to this script in the run dir.
import hashlib, os, shutil, sys

BASE = "/opt/testharness/repo/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu"
here = os.path.dirname(os.path.abspath(__file__))
# the runner may place data in a data/ subdir or alongside; search both
def find(name):
    for cand in (os.path.join(here, name), os.path.join(here, "data", name),
                 os.path.join(os.getcwd(), name), os.path.join(os.getcwd(), "data", name)):
        if os.path.exists(cand):
            return cand
    for root, _dirs, files in os.walk(here):
        if name in files:
            return os.path.join(root, name)
    return None

expect = {
    "g6lc_pcie_rc.sv": None,
    "g6lc_xhci_regs.sv": None,
}
dests = {
    "g6lc_pcie_rc.sv": os.path.join(BASE, "pcie", "g6lc_pcie_rc.sv"),
    "g6lc_xhci_regs.sv": os.path.join(BASE, "usb", "g6lc_xhci_regs.sv"),
}
rc = 0
for name, _ in expect.items():
    src = find(name)
    if not src:
        print(f"INSTALL_FAIL {name}: payload not found near {here}")
        rc = 1
        continue
    data = open(src, "rb").read()
    sha = hashlib.sha256(data).hexdigest()
    dst = dests[name]
    if not os.path.exists(dst):
        print(f"INSTALL_FAIL {name}: destination missing {dst}")
        rc = 1
        continue
    shutil.copyfile(src, dst)
    back = hashlib.sha256(open(dst, "rb").read()).hexdigest()
    ok = back == sha
    print(f"INSTALL_{'OK' if ok else 'FAIL'} {name} sha256={sha[:16]} bytes={len(data)}")
    if not ok:
        rc = 1
print("INSTALL_DONE rc=%d" % rc)
sys.exit(rc)
