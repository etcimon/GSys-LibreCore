# stage the v5 source tree: clone the v4 build source snapshot (which carries
# the complete spec-aligned usb/pcie integration), then replace the two
# fixed rtl files with the uploaded payloads, sha256-verified.
import hashlib, os, shutil, subprocess, sys

V2SRC = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v2/output/source"
V5 = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v5"
V5SRC = os.path.join(V5, "output", "source")
WS = "build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu"

here = os.path.dirname(os.path.abspath(__file__))
def find(name):
    for base in (here, os.path.dirname(here), os.getcwd()):
        for root, _dirs, files in os.walk(base):
            if name in files:
                return os.path.join(root, name)
    return None

if os.path.exists(V5SRC):
    print("STAGE_SKIP: v5 source already exists")
else:
    os.makedirs(os.path.dirname(V5SRC), exist_ok=True)
    # hardlink clone (cheap); the two replaced files are unlinked first so
    # the v2 snapshot is never written through the links
    r = subprocess.run(["cp", "-al", V2SRC, V5SRC])
    if r.returncode != 0:
        print("STAGE_FAIL cp rc=%d" % r.returncode); sys.exit(1)
    print("STAGE_CLONE_OK")

rc = 0
for name, sub in (("g6lc_pcie_rc.sv", "pcie"), ("g6lc_xhci_regs.sv", "usb")):
    src = find(name)
    dst = os.path.join(V5SRC, WS, sub, name)
    if not src:
        print("STAGE_FAIL %s payload missing" % name); rc = 1; continue
    if os.path.exists(dst):
        os.unlink(dst)  # break the hardlink before replacing
    shutil.copyfile(src, dst)
    a = hashlib.sha256(open(src, "rb").read()).hexdigest()
    b = hashlib.sha256(open(dst, "rb").read()).hexdigest()
    print("STAGE_%s %s sha256=%s" % ("OK" if a == b else "FAIL", name, b[:16]))
    if a != b: rc = 1
    # sanity: the fix markers must be present in the staged copies
    txt = open(dst, "rb").read()
    if name == "g6lc_pcie_rc.sv" and b"posted write semantics" not in txt:
        print("STAGE_FAIL rc fix marker absent"); rc = 1
    if name == "g6lc_xhci_regs.sv" and b"iman_clr_suppress" not in txt:
        print("STAGE_FAIL iman fix marker absent"); rc = 1
print("STAGE_DONE rc=%d" % rc)
sys.exit(rc)
