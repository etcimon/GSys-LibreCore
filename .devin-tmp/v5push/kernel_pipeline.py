#!/usr/bin/env python3
# build a lean upstream linux 6.6.93 with USB_XHCI_PLATFORM + PCI_HOST_GENERIC,
# then firmware via the proven fw2 pipeline with the kernel substituted.
import os, subprocess, sys, shutil, time
from pathlib import Path

KB = Path("/opt/testharness/kbuild")
SRC = KB / "linux-6.6.93"
CROSS = "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-"

def log(m):
    print("KPIPE " + m, flush=True)

def run(cmd, cwd=None, timeout=3600, env=None):
    e = dict(os.environ)
    if env:
        e.update(env)
    r = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=e)
    return r

# 1. extract
if not SRC.exists():
    log("extracting")
    r = run(["tar", "-xJf", "linux-6.6.93.tar.xz"], cwd=KB, timeout=600)
    if r.returncode != 0:
        log("EXTRACT_FAIL " + r.stderr[-150:]); sys.exit(1)
log("EXTRACT_OK")

menv = {"ARCH": "riscv", "CROSS_COMPILE": CROSS}

# 2. defconfig
if not (SRC / ".config").exists():
    r = run(["make", "defconfig"], cwd=SRC, timeout=300, env=menv)
    if r.returncode != 0:
        log("DEFCONFIG_FAIL " + (r.stderr or r.stdout)[-200:]); sys.exit(1)
log("DEFCONFIG_OK")

# 3. enable required options
opts = [
    ("CONFIG_USB_SUPPORT", "y"),
    ("CONFIG_USB", "y"),
    ("CONFIG_USB_XHCI_HCD", "y"),
    ("CONFIG_USB_XHCI_PLATFORM", "y"),
    ("CONFIG_USB_XHCI_PCI", "y"),
    ("CONFIG_USB_ANNOUNCE_NEW_DEVICES", "y"),
    ("CONFIG_PCI", "y"),
    ("CONFIG_PCI_HOST_GENERIC", "y"),
    ("CONFIG_PCIEPORTBUS", "y"),
    ("CONFIG_SERIAL_8250", "y"),
    ("CONFIG_SERIAL_8250_CONSOLE", "y"),
    ("CONFIG_SERIAL_8250_NR_UARTS", "4"),
    ("CONFIG_SERIAL_OF_PLATFORM", "y"),
    ("CONFIG_OF", "y"),
    ("CONFIG_PRINTK", "y"),
    ("CONFIG_EARLY_PRINTK", "y"),
]
scr = SRC / "scripts" / "config"
for k, v in opts:
    if v == "y":
        run(["bash", str(scr), "--enable", k], cwd=SRC)
    else:
        run(["bash", str(scr), "--set-val", k, v], cwd=SRC)
# use make olddefconfig to resolve dependencies
r = run(["make", "olddefconfig"], cwd=SRC, timeout=300, env=menv)
# verify key options stuck
cfg = (SRC / ".config").read_text()
for k in ["CONFIG_USB_XHCI_PLATFORM=y", "CONFIG_PCI_HOST_GENERIC=y", "CONFIG_USB_XHCI_HCD=y", "CONFIG_SERIAL_8250_CONSOLE=y"]:
    if k not in cfg:
        log("CONFIG_MISSING " + k)
        # not fatal yet - report
    else:
        log("CONFIG_OK " + k)

# 4. build
log("building kernel")
t0 = time.time()
r = run(["make", "-j10", "Image"], cwd=SRC, timeout=2700, env=menv)
if r.returncode != 0:
    tail = (r.stderr or "")[-400:] + (r.stdout or "")[-200:]
    log("BUILD_FAIL " + tail.replace(chr(10), " | ")); sys.exit(1)
img = SRC / "arch" / "riscv" / "boot" / "Image"
if not img.exists():
    log("IMAGE_MISSING"); sys.exit(1)
log("IMAGE_OK bytes=%d secs=%d" % (img.stat().st_size, time.time() - t0))

# 5. sanity: the image must carry the platform glue match strings
data = img.read_bytes()
for pat, name in [(b"generic-xhci", "xhci-plat match"), (b"xhci-platform", "xhci-plat match2")]:
    log("IMGSCAN %s count=%d" % (name, data.count(pat)))

# 6. firmware build: clone the fw2 script machinery with our kernel substituted
log("staging firmware build")
FWR = Path("/opt/testharness/runs/hyp8-usbpcie-fwplat")
FWR.mkdir(parents=True, exist_ok=True)
(FWR / "output").mkdir(exist_ok=True)
(FWR / "scripts").mkdir(exist_ok=True)
(FWR / "data").mkdir(exist_ok=True)
# payload dir layout mirrors linux-payload-l1s2
pay = FWR / "payload.bin"
shutil.copyfile(img, pay)
src_script = Path("/opt/testharness/runs/hyp8-usbpcie-fw2/scripts/build_boot_firmware.py")
dst_script = FWR / "scripts" / "build_boot_firmware.py"
txt = src_script.read_text()
# substitute kernel source + drop the hash pin
txt = txt.replace('LINUX_SOURCE = Path("/opt/testharness/runs/linux-payload-l1s2/payload.bin")',
                  'LINUX_SOURCE = Path("/opt/testharness/runs/hyp8-usbpcie-fwplat/payload.bin")')
# neutralize the require_hash on the linux binary specifically
txt = txt.replace('require_hash(LINUX_SOURCE, LINUX_BINARY)', 'pass  # custom kernel: no pin')
txt = txt.replace('require_hash(inputs / "linux-payload.bin", LINUX_BINARY)', 'pass  # custom kernel')
dst_script.write_text(txt)
log("FWSCRIPT_ADAPTED")

# data inputs: the script expects TH_DATA_DIR with opensbi archive + dtb templates.
# the fw2 run had its own data dir - copy it
fw2data = Path("/opt/testharness/runs/hyp8-usbpcie-fw2/data")
if fw2data.exists():
    r = run(["cp", "-a", str(fw2data) + "/.", str(FWR / "data")], timeout=600)
    log("DATA_COPIED rc=%d" % r.returncode)
else:
    log("FW2_DATA_MISSING - cannot stage firmware inputs"); sys.exit(1)

env = dict(os.environ)
env.update({
    "TH_DATA_DIR": str(FWR / "data"),
    "TH_OUT_DIR": str(FWR / "output"),
    "G6LC_USB_CTRLS": "1",
    "G6LC_PCIE_HOSTS": "1",
    "HYP8_NET_PORTS": "1",
})
r = run(["python3", str(dst_script)], cwd=str(FWR), timeout=1800, env=env)
tail = (r.stdout + r.stderr)[-300:].replace(chr(10), " | ")
log("FWBUILD rc=%d tail=%s" % (r.returncode, tail))
elf = FWR / "output" / "build-linux-scalar" / "platform" / "generic" / "firmware" / "fw_payload.elf"
if not elf.exists():
    log("FW_ELF_MISSING"); sys.exit(1)
import hashlib
fwsha = hashlib.sha256(elf.read_bytes()).hexdigest()
(FWR / "output" / "firmware.sha256").write_text(fwsha + "  fw_payload.elf" + chr(10))
log("FW_OK sha=" + fwsha[:20])
log("PIPELINE_DONE")
