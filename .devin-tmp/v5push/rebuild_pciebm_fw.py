# rebuild the pcie baremetal witness firmware with the corrected msi doorbell
# address (0x70FFF000 = top 4K of the 256MiB window). patches the one-line
# witness define in the remote copy, recompiles with the baremetal linker
# script, then rebuilds the opensbi fw_payload.
import os, subprocess, sys

def sh(cmd, check=True):
    r = subprocess.run(["bash", "-c", cmd], capture_output=True, text=True)
    if check and r.returncode != 0:
        print("FW_FAIL cmd rc=%d: %s" % (r.returncode, (r.stderr or r.stdout)[-300:]))
        sys.exit(1)
    return r.stdout

# locate the uploaded linker script payload
here = os.path.dirname(os.path.abspath(__file__))
ld = None
for base in (here, os.path.dirname(here), os.getcwd()):
    for root, _dirs, files in os.walk(base):
        if "baremetal.ld" in files:
            ld = os.path.join(root, "baremetal.ld")
            break
if not ld:
    print("FW_FAIL baremetal.ld payload missing"); sys.exit(1)

src = "/tmp/pcie_bm.c"
if not os.path.exists(src):
    print("FW_FAIL /tmp/pcie_bm.c missing"); sys.exit(1)
txt = open(src).read()
if "0x70FFF000" in txt:
    print("FW_NOTE msi addr already fixed")
elif "0x61FFF000" in txt:
    txt = txt.replace("0x61FFF000", "0x70FFF000")
    open(src, "w").write(txt)
    print("FW_PATCHED msi addr 0x61FFF000 -> 0x70FFF000")
else:
    print("FW_FAIL msi define not found"); sys.exit(1)

TC = "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-"
sh(TC + "gcc -O2 -march=rv64imafdc_zicsr_zifencei -mabi=lp64 -nostdlib -nostartfiles "
   "-T " + ld + " -o /tmp/pcie_bm.elf /tmp/pcie_bm.c")
sh(TC + "objcopy -O binary /tmp/pcie_bm.elf /tmp/pcie_bm.bin")
sz = os.path.getsize("/tmp/pcie_bm.bin")
print("FW_PAYLOAD_BIN bytes=%d" % sz)
# verify the entry layout: first instructions at 0x80200000 set up the in-image stack
out = sh(TC + "objdump -d /tmp/pcie_bm.elf | head -20")
print("FW_ENTRY_OK" if "80200000" in out else "FW_ENTRY_SUSPECT")
r = subprocess.run(["bash", "/opt/testharness/smt2pkg/netboot-usbbm/build_fw_pciebm.sh"],
                   capture_output=True, text=True)
tail = (r.stdout + r.stderr)[-400:]
print("FW_BUILD_RC=%d %s" % (r.returncode, tail.replace("\n", " | ")))
if r.returncode == 0:
    print("FW_DONE")
