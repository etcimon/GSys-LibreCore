# stage v6 source tree (clone v5 tree, overlay the ext-cap xhci regs fix),
# then launch the v6 model build detached. one-shot turnkey.
import hashlib, os, shutil, subprocess, sys

V5SRC = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v5/output/source"
V6 = "/opt/testharness/runs/hyp8-usbpcie-witness-build-v6"
V6SRC = os.path.join(V6, "output", "source")
WS = "build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu"

here = os.path.dirname(os.path.abspath(__file__))
def find(name):
    for base in (here, os.path.dirname(here), os.getcwd()):
        for root, _dirs, files in os.walk(base):
            if name in files:
                return os.path.join(root, name)
    return None

# 1. clone
if os.path.exists(V6SRC):
    print("STAGE_SKIP: v6 source already exists")
else:
    os.makedirs(os.path.dirname(V6SRC), exist_ok=True)
    r = subprocess.run(["cp", "-al", V5SRC, V6SRC])
    if r.returncode != 0:
        print("STAGE_FAIL cp rc=%d" % r.returncode); sys.exit(1)
    print("STAGE_CLONE_OK")

# 2. overlay the ext-cap regs leaf (replace, never write through hardlinks)
src = find("g6lc_xhci_regs.sv")
dst = os.path.join(V6SRC, WS, "usb", "g6lc_xhci_regs.sv")
if not src:
    print("STAGE_FAIL payload missing"); sys.exit(1)
if os.path.exists(dst):
    os.unlink(dst)
shutil.copyfile(src, dst)
a = hashlib.sha256(open(src, "rb").read()).hexdigest()
b = hashlib.sha256(open(dst, "rb").read()).hexdigest()
if a != b:
    print("STAGE_FAIL sha mismatch"); sys.exit(1)
print("STAGE_OVERLAY_OK sha256=" + a[:16])
# sanity: the file must carry the ext cap and the iman fix
data = open(dst, "rb").read()
for marker in (b"0C00_0001", b"iman_clr_suppress"):
    if marker not in data:
        print("STAGE_FAIL marker " + marker.decode() + " absent"); sys.exit(1)
print("STAGE_MARKERS_OK")

# 3. write the build script (v5 recipe, v6 paths)
bs = '''#!/usr/bin/env bash
set -euo pipefail
OUT=/opt/testharness/runs/hyp8-usbpcie-witness-build-v6/output
SRC="$OUT/source"
export CVA6_REPO_DIR="$SRC"
export SOFT_LADDER_BUILD_TARGET=g6lc64_hyp8_netboot
export HYP8_BUILD_TARGET=g6lc64_hyp8_netboot
export SOFT_LADDER_VERLIB="$OUT/model"
export SOFT_LADDER_BUILD_JOBS=8
export SOFT_LADDER_VERILATOR_THREADS=2
export VERILATOR_FLAVOUR=g6lc
export VERILATOR_INSTALL_DIR=/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo
export VERILATOR_ROOT="$VERILATOR_INSTALL_DIR/runtime"
export VLT_HOME="$VERILATOR_INSTALL_DIR"
export SPIKE_INSTALL_DIR=/opt/testharness/toolchains/spike
export RISCV=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3
VLT_G="-GNetDataWidth=64 -GNetCacheInvalEn=1 -GNetNumPorts=4 -GNetPortSpeedMbps=256'h000000000000000000000000000000000000271000001388000009c4000003e8"
export BUILD_VLT_ARGS="$VLT_G"
export SOFT_LADDER_BUILD_VLT_ARGS="$VLT_G"
mkdir -p "$SOFT_LADDER_VERLIB"
cd "$SRC"
bash verif/regress/remote/hyp8/hyp8-build-harness.sh hyp8 > "$OUT/build-harness.log" 2>&1
rc=$?
echo "MODEL_BUILD_DONE rc=$rc" >> "$OUT/build-harness.log"
ls -la "$SOFT_LADDER_VERLIB/Variane_testharness" >> "$OUT/build-harness.log" 2>&1 || true
'''
bp = os.path.join(V6, "build_v6.sh")
open(bp, "w").write(bs)
os.chmod(bp, 0o755)
logf = os.path.join(V6, "build-launch.log")
r = subprocess.run(["bash", "-c", "nohup bash %s > %s 2>&1 & echo $!" % (bp, logf)],
                   capture_output=True, text=True)
print("V6_BUILD_LAUNCHED pid=" + r.stdout.strip())
