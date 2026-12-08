# stage v7 source tree (clone v6 tree, overlay the revision-encoding-corrected
# xhci regs leaf), then launch the v7 model build detached. one-shot turnkey.
# payload is placed at PAYLOAD by the invoker before running this script.
import hashlib, os, shutil, subprocess, sys

V6SRC = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v6/output/source"
V7 = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v7"
V7SRC = os.path.join(V7, "output", "source")
WS = "build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu"
PAYLOAD = os.path.join(V7, "g6lc_xhci_regs.sv.payload")

if os.path.exists(V7SRC):
    print("STAGE_SKIP: v7 source already exists")
else:
    os.makedirs(os.path.dirname(V7SRC), exist_ok=True)
    r = subprocess.run(["cp", "-al", V6SRC, V7SRC])
    if r.returncode != 0:
        print("STAGE_FAIL cp rc=%d" % r.returncode); sys.exit(1)
    print("STAGE_CLONE_OK")

dst = os.path.join(V7SRC, WS, "usb", "g6lc_xhci_regs.sv")
if not os.path.exists(PAYLOAD):
    print("STAGE_FAIL payload missing"); sys.exit(1)
if os.path.exists(dst):
    os.unlink(dst)
shutil.copyfile(PAYLOAD, dst)
a = hashlib.sha256(open(PAYLOAD, "rb").read()).hexdigest()
b = hashlib.sha256(open(dst, "rb").read()).hexdigest()
if a != b:
    print("STAGE_FAIL sha mismatch"); sys.exit(1)
print("STAGE_OVERLAY_OK sha256=" + a[:16])
data = open(dst, "rb").read()
for marker in (b"0200_0002", b"iman_clr_suppress", b"0C00_0001"):
    if marker not in data:
        print("STAGE_FAIL marker " + marker.decode() + " absent"); sys.exit(1)
print("STAGE_MARKERS_OK")

bs = open("/opt/testharness/runs/hyp8-usbpcie-witness-build-v6/build_v6.sh").read()
bs = bs.replace("hyp8-usbpcie-witness-build-v6", "hyp8-usbpcie-witness-build-v7")
bp = os.path.join(V7, "build_v7.sh")
open(bp, "w").write(bs)
os.chmod(bp, 0o755)
logf = os.path.join(V7, "build-launch.log")
r = subprocess.run(["bash", "-c",
    "setsid nohup bash %s > %s 2>&1 < /dev/null & echo $!" % (bp, logf)],
    capture_output=True, text=True)
print("V7_BUILD_LAUNCHED pid=" + r.stdout.strip(), flush=True)
