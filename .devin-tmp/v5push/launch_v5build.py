# launch the v5 model build detached on the remote. verifies the staged
# source carries both fixes first, then nohup-launches the build script.
import os, subprocess, sys

V5SRC = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v5/output/source"
WS = V5SRC + "/build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu"
ok = True
for path, marker in (
    (WS + "/pcie/g6lc_pcie_rc.sv", b"posted write semantics"),
    (WS + "/usb/g6lc_xhci_regs.sv", b"iman_clr_suppress"),
):
    if not os.path.exists(path):
        print("LAUNCH_FAIL missing " + path); ok = False; continue
    if marker not in open(path, "rb").read():
        print("LAUNCH_FAIL marker absent in " + path); ok = False
if not ok:
    sys.exit(1)
script = None
here = os.path.dirname(os.path.abspath(__file__))
for base in (here, os.path.dirname(here), os.getcwd()):
    for root, _dirs, files in os.walk(base):
        if "build_v5.sh" in files:
            script = os.path.join(root, "build_v5.sh")
            break
if not script:
    print("LAUNCH_FAIL build_v5.sh payload missing"); sys.exit(1)
dst = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v5/build_v5.sh"
import shutil
shutil.copyfile(script, dst)
os.chmod(dst, 0o755)
logf = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v5/build-launch.log"
cmd = f"nohup bash {dst} > {logf} 2>&1 & echo $!"
r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
print("LAUNCH_OK pid=" + r.stdout.strip())
