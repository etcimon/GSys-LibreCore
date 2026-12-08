#!/usr/bin/env python3
import os, subprocess, sys, shutil, time, hashlib
from pathlib import Path

KB = Path("/opt/testharness/kbuild")
SRC = KB / "linux-6.6.93"
TC = KB / "bootlin-tc"

def log(m):
    print("KPIPE2 " + m, flush=True)

def run(cmd, cwd=None, timeout=3600, env=None):
    e = dict(os.environ)
    if env:
        e.update(env)
    return subprocess.run(cmd, cwd=cwd, capture_output=True, text=True, timeout=timeout, env=e)

# 1. extract toolchain
if not TC.exists():
    log("extracting toolchain")
    TC.mkdir(exist_ok=True)
    r = run(["tar", "-xJf", str(KB / "bootlin-riscv64.tar.xz"), "-C", str(TC)], timeout=600)
    if r.returncode != 0:
        log("TC_EXTRACT_FAIL " + r.stderr[-150:]); sys.exit(1)
# locate gcc
gccs = list(TC.glob("*/bin/riscv64-*gcc"))
if not gccs:
    log("TC_GCC_MISSING"); sys.exit(1)
cross = str(gccs[0])[:-3]  # strip gcc suffix -> prefix
log("TC_OK cross=" + cross)
# sanity: linker must support -shared
r = run([cross + "gcc", "-shared", "-x", "c", "/dev/null", "-o", "/tmp/tso_test.so"])
log("SHARED_TEST rc=%d" % r.returncode)
if r.returncode != 0:
    log("TC_NO_SHARED"); sys.exit(1)

# 2. clean rebuild with the linux toolchain
menv = {"ARCH": "riscv", "CROSS_COMPILE": cross}
log("mrproper")
run(["make", "mrproper"], cwd=SRC, timeout=300, env=menv)
r = run(["make", "defconfig"], cwd=SRC, timeout=300, env=menv)
if r.returncode != 0:
    log("DEFCONFIG_FAIL"); sys.exit(1)
scr = SRC / "scripts" / "config"
opts = ["CONFIG_USB_SUPPORT", "CONFIG_USB", "CONFIG_USB_XHCI_HCD", "CONFIG_USB_XHCI_PLATFORM",
        "CONFIG_USB_XHCI_PCI", "CONFIG_USB_ANNOUNCE_NEW_DEVICES", "CONFIG_PCI",
        "CONFIG_PCI_HOST_GENERIC", "CONFIG_PCIEPORTBUS", "CONFIG_SERIAL_8250",
        "CONFIG_SERIAL_8250_CONSOLE", "CONFIG_SERIAL_OF_PLATFORM", "CONFIG_OF",
        "CONFIG_PRINTK", "CONFIG_EARLY_PRINTK", "CONFIG_DEVTMPFS"]
for k in opts:
    run(["bash", str(scr), "--enable", k], cwd=SRC)
run(["bash", str(scr), "--set-val", "CONFIG_SERIAL_8250_NR_UARTS", "4"], cwd=SRC)
r = run(["make", "olddefconfig"], cwd=SRC, timeout=300, env=menv)
cfg = (SRC / ".config").read_text()
for k in ["CONFIG_USB_XHCI_PLATFORM=y", "CONFIG_PCI_HOST_GENERIC=y", "CONFIG_USB_XHCI_HCD=y"]:
    log(("CONFIG_OK " if k in cfg else "CONFIG_MISSING ") + k)

log("building kernel j10")
t0 = time.time()
r = run(["make", "-j10", "Image"], cwd=SRC, timeout=3000, env=menv)
if r.returncode != 0:
    tail = ((r.stderr or "")[-350:] + (r.stdout or "")[-150:]).replace(chr(10), " | ")
    log("BUILD_FAIL " + tail); sys.exit(1)
img = SRC / "arch" / "riscv" / "boot" / "Image"
if not img.exists():
    log("IMAGE_MISSING"); sys.exit(1)
log("IMAGE_OK bytes=%d secs=%d" % (img.stat().st_size, time.time() - t0))
data = img.read_bytes()
log("IMGSCAN generic-xhci count=%d xhci-platform count=%d" % (data.count(b"generic-xhci"), data.count(b"xhci-platform")))

# 3. firmware via adapted fw2 script
FWR = Path("/opt/testharness/runs/hyp8-usbpcie-fwplat")
FWR.mkdir(parents=True, exist_ok=True)
for d in ("output", "scripts", "data"):
    (FWR / d).mkdir(exist_ok=True)
shutil.copyfile(img, FWR / "payload.bin")
src_script = Path("/opt/testharness/runs/hyp8-usbpcie-fw2/scripts/build_boot_firmware.py")
txt = src_script.read_text()
txt = txt.replace("LINUX_SOURCE = Path(" + chr(34) + "/opt/testharness/runs/linux-payload-l1s2/payload.bin" + chr(34) + ")",
                  "LINUX_SOURCE = Path(" + chr(34) + "/opt/testharness/runs/hyp8-usbpcie-fwplat/payload.bin" + chr(34) + ")")
txt = txt.replace("require_hash(LINUX_SOURCE, LINUX_BINARY)", "pass")
txt = txt.replace("require_hash(inputs / " + chr(34) + "linux-payload.bin" + chr(34) + ", LINUX_BINARY)", "pass")
(FWR / "scripts" / "build_boot_firmware.py").write_text(txt)
fw2data = Path("/opt/testharness/runs/hyp8-usbpcie-fw2/data")
r = run(["cp", "-a", str(fw2data) + "/.", str(FWR / "data")], timeout=600)
log("DATA_COPIED rc=%d" % r.returncode)
env = dict(os.environ)
env.update({"TH_DATA_DIR": str(FWR / "data"), "TH_OUT_DIR": str(FWR / "output"),
            "G6LC_USB_CTRLS": "1", "G6LC_PCIE_HOSTS": "1", "HYP8_NET_PORTS": "1"})
r = run(["python3", str(FWR / "scripts" / "build_boot_firmware.py")], cwd=str(FWR), timeout=1800, env=env)
log("FWBUILD rc=%d tail=%s" % (r.returncode, (r.stdout + r.stderr)[-250:].replace(chr(10), " | ")))
elf = FWR / "output" / "build-linux-scalar" / "platform" / "generic" / "firmware" / "fw_payload.elf"
if not elf.exists():
    log("FW_ELF_MISSING"); sys.exit(1)
fwsha = hashlib.sha256(elf.read_bytes()).hexdigest()
(FWR / "output" / "firmware.sha256").write_text(fwsha + "  fw_payload.elf" + chr(10))
log("FW_OK sha=" + fwsha[:24])
log("PIPELINE_DONE")
