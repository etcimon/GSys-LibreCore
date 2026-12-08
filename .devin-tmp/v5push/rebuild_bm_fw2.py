# compile both baremetal witnesses with the plic validation markers and
# rebuild their opensbi fw_payloads. payloads: xhci_bm.c pcie_bm.c baremetal.ld
import hashlib, os, shutil, subprocess, sys

def sh(cmd, check=True):
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
    if check and r.returncode != 0:
        print("FW_FAIL rc=%d: %s" % (r.returncode, (r.stderr or r.stdout)[-300:]))
        sys.exit(1)
    return r.stdout

here = os.path.dirname(os.path.abspath(__file__))
def find(name):
    for base in (here, os.path.dirname(here), os.getcwd()):
        for root, _dirs, files in os.walk(base):
            if name in files:
                return os.path.join(root, name)
    return None

for name in ("xhci_bm.c", "pcie_bm.c", "baremetal.ld"):
    src = find(name)
    if not src:
        print("FW_FAIL payload missing " + name); sys.exit(1)
    shutil.copyfile(src, "/tmp/" + name)
print("FW_SOURCES_STAGED")

TC = "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-"
for tag in ("xhci", "pcie"):
    sh(TC + "gcc -O2 -mcmodel=medany -march=rv64imafdc_zicsr_zifencei -mabi=lp64 "
       "-nostdlib -nostartfiles -T /tmp/baremetal.ld -o /tmp/%s_bm.elf /tmp/%s_bm.c 2>/dev/null" % (tag, tag))
    sh(TC + "objcopy -O binary /tmp/%s_bm.elf /tmp/%s_bm.bin" % (tag, tag))
    print("FW_%s_BIN bytes=%d" % (tag.upper(), os.path.getsize("/tmp/%s_bm.bin" % tag)))

# xhci payload path in the usb build script is /tmp/xhci_bm.bin; pcie uses /tmp/pcie_bm.bin
r1 = subprocess.run(["bash", "/opt/testharness/smt2pkg/netboot-usbbm/build_fw.sh"],
                    capture_output=True, text=True)
print("FW_USB_BUILD rc=%d %s" % (r1.returncode, (r1.stdout + r1.stderr)[-120:].replace("\n", " | ")))
r2 = subprocess.run(["bash", "/opt/testharness/smt2pkg/netboot-usbbm/build_fw_pciebm.sh"],
                    capture_output=True, text=True)
print("FW_PCIE_BUILD rc=%d %s" % (r2.returncode, (r2.stdout + r2.stderr)[-120:].replace("\n", " | ")))
for tag in ("usbbm", "pciebm"):
    p = "/opt/testharness/runs/fw1cpu-%s/output/firmware.sha256" % tag
    if os.path.exists(p):
        print("FW_SHA_%s %s" % (tag.upper(), open(p).read().split()[0][:16]))
print("FW_DONE")
