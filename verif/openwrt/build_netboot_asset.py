#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Build the OpenWrt networking-boot witness firmware asset on the testharness.

This is the promoted, parameterized form of the ad-hoc
``.devin-tmp/build_*xrd*_asset.py`` scripts. It reuses the proven
xrd-class boot witness inputs:

* the skipfree/mvmemcpy patched xrd kernel Image, whose final bytes are the
  align8 initramfs cpio at a fixed offset (0x1e00000, landing at the DTB
  initrd-start 0x82000000 because the payload loads at 0x80200000);
* the align8 cpio itself, into which ``netboot_init.sh`` is injected as
  ``/init`` with ``inject_initramfs_init.py`` (full rootfs preserved, so
  wget/opkg/network services all ship);
* the validated imcr8-class DTB, text-patched to (a) remove the virtio
  initcall blacklist entries that would otherwise prevent virtio-mmio/net
  probing, (b) add the virtio-mmio device node, and (c) match the initrd
  range to the rebuilt cpio size.

The output is a complete fw_payload.elf plus its sha256 and the launch
parameters for ``run_hyp8_witness.py``. This script never executes a CPU
model.
"""
from __future__ import annotations

import argparse
import base64
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "verif/regress/remote"))
import testharness_proxy as th  # noqa: E402

# Byte budget/geometry of the proven xrd asset family.
INITRD_START = 0x82000000
KERNEL_PAYLOAD_BASE = 0x80200000
CPIO_IMAGE_OFFSET = INITRD_START - KERNEL_PAYLOAD_BASE  # 0x1e00000

REMOTE_BUILDER = r'''
import re, subprocess, sys
from pathlib import Path

base = Path("/opt/testharness/smt2pkg")
work = Path(sys.argv[1])
init_script = Path(sys.argv[2])
tag = sys.argv[3]

img_src = base / "Image-openwrt-nohvc-zempty-xrd64-mvmemcpy-a8cpio-skipfree"
cpio_src = base / "initramfs_data.align8.cpio"
dtb_src = base / "lean/g6lc-hyp8-initblj12xrdzfast0imcr8.dtb"
for p in (img_src, cpio_src, dtb_src):
    if not p.exists():
        raise SystemExit(f"missing input {p}")

# --- 1. inject /init into the align8 cpio -------------------------------
new_cpio = work / "initramfs_netboot.cpio"
rc = subprocess.run([
    sys.executable, str(work / "inject_initramfs_init.py"),
    "--cpio", str(cpio_src), "--init", str(init_script),
    "--out", str(new_cpio),
], capture_output=True, text=True)
print(rc.stdout.strip())
if rc.returncode != 0:
    print(rc.stderr[-2000:])
    raise SystemExit("initramfs injection failed")

# --- 2. rebuild the image blob: xrd head + injected cpio ----------------
img = img_src.read_bytes()
head = img[:0x1e00000]
cpio = new_cpio.read_bytes()
if len(cpio) > 0x1f00000:
    raise SystemExit("cpio exceeds the 31 MiB initrd budget of the 64 MiB memory map")
blob = head + cpio
# zero-pad the tail to 4 KiB so trailing memory is deterministic
blob += b"\0" * ((4096 - len(blob) % 4096) % 4096)
out_img = work / f"Image-netboot-{tag}"
out_img.write_bytes(blob)
print(f"ASSET_IMAGE len={len(blob)} cpio={len(cpio)}")

# virtio-net config smoke check: driver strings must be inside the kernel
vcheck = blob[:0x1e00000]
for needle in (b"virtio_net", b"virtio_mmio"):
    print("KERNEL_HAS", needle.decode(), needle in vcheck)

# --- 3. DTB surgery -------------------------------------------------------
dts = subprocess.run(["dtc", "-I", "dtb", "-O", "dts", str(dtb_src)],
                     capture_output=True, text=True).stdout
m = re.search(r'bootargs = "([^"]*)"', dts)
if not m:
    raise SystemExit("no bootargs in DTB")
bootargs = m.group(1)
# rdinit=/sbin/init would bypass the injected /init (the kernel default
# ramdisk command is /init only when rdinit does not override it).
entries = [x for x in bootargs.split()
           if not x.startswith("initcall_blacklist=") and not x.startswith("rdinit=")]
bl = [x for x in bootargs.split() if x.startswith("initcall_blacklist=")]
new_bl = []
# The witness needs the virtio transport/drivers and the IPv4/packet stack
# probed; everything else in the speed-oriented blacklist stays blacklisted.
UNBLOCK = ("virtio", "inet_init", "inet6_init", "packet_init")
if bl:
    items = bl[0].split("=", 1)[1].split(",")
    def blocked(x):
        return any(x == u or (u.endswith("*") and x.startswith(u[:-1])) or
                   (u == "virtio" and x.startswith("virtio")) for u in UNBLOCK)
    kept = [x for x in items if not blocked(x)]
    dropped = [x for x in items if blocked(x)]
    print("BLACKLIST_DROPPED", ",".join(dropped))
    if kept:
        new_bl.append("initcall_blacklist=" + ",".join(kept))
new_bootargs = " ".join(entries + new_bl)
dts = dts[:m.start(1)] + new_bootargs + dts[m.end(1):]

# initrd-end follows the rebuilt cpio size
initrd_end = 0x82000000 + len(cpio)
dts, n = re.subn(r"linux,initrd-end = <0x00 0x[0-9a-fA-F]+>",
                 f"linux,initrd-end = <0x00 0x{initrd_end:x}>", dts)
if n != 1:
    raise SystemExit("initrd-end substitution failed")

# virtio-mmio node inside soc, before the uart node (same plumbing as the
# committed platform dtsi: first slot of the legacy Ethernet aperture,
# PLIC source 12).
node = (
    "\n\t\tvirtio_mmio@30008000 {\n"
    "\t\t\tcompatible = \"virtio,mmio\";\n"
    "\t\t\treg = <0x00 0x30008000 0x00 0x200>;\n"
    "\t\t\tinterrupt-parent = <0x03>;\n"
    "\t\t\tinterrupts = <0x0c>;\n"
    "\t\t};\n"
)
anchor = "\t\tuart@10000000 {"
if anchor not in dts:
    raise SystemExit("uart anchor not found in DTS")
if "virtio_mmio" in dts:
    raise SystemExit("virtio_mmio already present in DTS")
dts = dts.replace(anchor, node + anchor, 1)

out_dts = work / f"g6lc-hyp8-netboot-{tag}.dts"
out_dtb = work / f"g6lc-hyp8-netboot-{tag}.dtb"
out_dts.write_text(dts)
rc = subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", str(out_dtb), str(out_dts)],
                    capture_output=True, text=True)
if rc.returncode != 0:
    print(rc.stderr[-1500:])
    raise SystemExit("dtc compile failed")
print("ASSET_DTB", out_dtb, out_dtb.stat().st_size)
print("BOOTARGS", new_bootargs[:160])
print("INITRD_END", hex(initrd_end))
'''


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--tag", default="netbootw1")
    ap.add_argument("--init", type=Path, default=ROOT / "verif/openwrt/netboot_init.sh")
    ap.add_argument("--host", default=os.environ.get("TH_REMOTE_HOST", th.HOST))
    args = ap.parse_args()

    if not args.init.is_file():
        raise SystemExit(f"init script not found: {args.init}")

    r = th.Remote(args.host)
    r.start_master()
    work = f"/opt/testharness/smt2pkg/netboot-{args.tag}"
    r.run(f"mkdir -p {work}", check=True, capture=True, timeout=15)

    # Upload the injection tool and init script (small files: base64 over ssh).
    for local, name in [
        (ROOT / "verif/openwrt/inject_initramfs_init.py", "inject_initramfs_init.py"),
        (ROOT / "verif/net/patch_opensbi_probe.py", "patch_opensbi_probe.py"),
        (args.init, "netboot_init.sh"),
    ]:
        blob = base64.b64encode(Path(local).read_bytes()).decode()
        r.run(f"echo {blob} | base64 -d > {work}/{name}", check=True, capture=True, timeout=20)

    # Run the remote builder: inject init, rebuild image, patch DTB.
    enc = base64.b64encode(REMOTE_BUILDER.encode()).decode()
    cmd = (
        f"echo {enc} | base64 -d > {work}/builder.py && "
        f"python3 {work}/builder.py {work} {work}/netboot_init.sh {args.tag}"
    )
    p = r.run(cmd + " 2>&1", capture=True, check=False, timeout=120)
    print(p.stdout)
    if p.returncode != 0:
        r.close()
        raise SystemExit("remote asset build failed")

    # OpenSBI firmware build. The imcr8sf bootwitness recipe (generic/hyp8min)
    # wedges on the netboot-class integration before kernel entry - the same
    # signature the netprobe campaign isolated, where PLATFORM=fpga/ariane is
    # required. Use the netprobe-proven OpenSBI tree and replicate its
    # fpga/ariane adaptations: extend the PLIC source count to the hyp8
    # complement and skip the ariane FDT fixups, which assume the legacy
    # peripheral map.
    opensbi = r"""#!/bin/bash
set -euo pipefail
WORK=%s
TAG=%s
BASE=/opt/testharness/smt2pkg
SRCMASTER=/opt/testharness/runs/hyp8-net-coherent-firmware2/output/opensbi
SRC=$WORK/opensbi-src
OUT=$BASE/out-$TAG
BUILD=$OUT/opensbi-build
RUN=/opt/testharness/runs/fw1cpu-$TAG/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
test -f "$SRCMASTER/Makefile" || { echo "OPENSBI_SOURCE_MISSING $SRCMASTER"; exit 1; }
test -d "$SRC" || cp -a "$SRCMASTER" "$SRC"
sed -i 's/#define ARIANE_PLIC_NUM_SOURCES[[:space:]]*3/#define ARIANE_PLIC_NUM_SOURCES 30/' "$SRC/platform/fpga/ariane/platform.c"
sed -i 's/^	fdt_fixups(fdt);/	(void)fdt;/' "$SRC/platform/fpga/ariane/platform.c"
python3 "$WORK/patch_opensbi_probe.py" "$SRC" --no-boot-prints --fast-mem --fast-build --fast-fdt >>"$OUT/build.log" 2>&1 || { echo "OPENSBI_PROBE_PATCH_FAILED"; exit 1; }
make -C "$SRC" O="$BUILD" PLATFORM=fpga/ariane   FW_TEXT_START=0x80000000   FW_PAYLOAD_PATH="$WORK/Image-netboot-$TAG"   FW_FDT_PATH="$WORK/g6lc-hyp8-netboot-$TAG.dtb"   CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y   PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >"$OUT/build.log" 2>&1
cp "$BUILD/platform/fpga/ariane/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
echo "FW_PAYLOAD_BUILT $RUN/fw_payload.elf"
""" % (work, args.tag)
    enc2 = base64.b64encode(opensbi.encode()).decode()
    p2 = r.run(
        f"echo {enc2} | base64 -d > {work}/build_fw.sh && bash {work}/build_fw.sh 2>&1 | tail -5",
        capture=True, check=False, timeout=300,
    )
    print(p2.stdout)
    r.close()
    if p2.returncode != 0:
        raise SystemExit("opensbi firmware build failed")
    print(f"ASSET_BUILD_COMPLETE tag={args.tag}")
    return 0



if __name__ == "__main__":
    sys.exit(main())
