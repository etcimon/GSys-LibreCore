# compile the extcap-extended xhci bm witness and rebuild its fw_payload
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

for name in ("xhci_bm.c", "baremetal.ld"):
    src = find(name)
    if not src:
        print("FW_FAIL missing " + name); sys.exit(1)
    shutil.copyfile(src, "/tmp/" + name)

TC = "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-"
sh(TC + "gcc -O2 -mcmodel=medany -march=rv64imafdc_zicsr_zifencei -mabi=lp64 "
   "-nostdlib -nostartfiles -T /tmp/baremetal.ld -o /tmp/xhci_bm.elf /tmp/xhci_bm.c 2>&1 | tail -3")
sh(TC + "objcopy -O binary /tmp/xhci_bm.elf /tmp/xhci_bm.bin")
n = os.path.getsize("/tmp/xhci_bm.bin")
print("FW_XHCI_BIN bytes=%d" % n)
# the bin must carry the extcap marker strings
data = open("/tmp/xhci_bm.bin", "rb").read()
print("FW_EXTCAP_MARKER", b"USBWIT_EXTCAP_OK" in data)
r = subprocess.run(["bash", "/opt/testharness/smt2pkg/netboot-usbbm/build_fw.sh"],
                   capture_output=True, text=True)
print("FW_BUILD rc=%d" % r.returncode)
p = "/opt/testharness/runs/fw1cpu-usbbm/output/firmware.sha256"
if os.path.exists(p):
    print("FW_SHA " + open(p).read().split()[0][:16])
print("FW_DONE")
