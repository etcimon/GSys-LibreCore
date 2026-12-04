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
* a witness DTS generated from the committed ``g6lc-hyp8-platform.dtsi``
  (the description proven on this model class by the netprobe campaign:
  correct cpu/intc/plic structure, virtio-mmio node already present) with
  a chosen node whose initcall blacklist keeps the networking stack —
  virtio-mmio/virtio-net probe and inet/packet init — and whose initrd
  range matches the rebuilt cpio size. The earlier camref2-derived DTB
  patching approach wedged the firmware in the OpenSBI trap handler.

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
for p in (img_src, cpio_src):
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

# --- 3. witness DTS from the committed netboot platform description --------
# The earlier approach (patching the camref2 bootwitness DTB) is abandoned:
# that DTB describes a different integration, and the firmware wedged in the
# OpenSBI trap handler with it. The netprobe-proven firmware instead uses
# the committed g6lc-hyp8-platform.dtsi, which describes this exact model:
# correct cpu/intc/plic structure and the virtio-mmio node already present.
initrd_end = 0x82000000 + len(cpio)
bootargs = (
    "console=ttyS0,115200 maxcpus=1 nokaslr rdinit=/init loglevel=7 "
    # Speed-oriented blacklist inherited from the boot campaign, minus the
    # networking stack this witness exists to exercise: virtio-mmio and
    # virtio-net probe, and inet_init/packet_init provide IPv4/AF_PACKET.
    # (inet6 stays blacklisted for boot time; wget is happy on IPv4.)
    "initcall_blacklist=inet6_init,br_init,vlan_proto_init,phy_init,"
    "phylink_init,fixed_mdio_bus_init,usb_init,xhci_hcd_init,xhci_pci_init,"
    "ehci_pci_init,usb_storage_driver_init,virtio_pci_driver_init,"
    "virtio_blk_init,virtio_gpu_driver_init,virtio_console_init,"
    "gen_pci_driver_init,fu740_pcie_driver_init,xilinx_pcie_driver_init,"
    "pcie_portdrv_init,spi_nor_module_init,sifive_spi_driver_init,"
    "mmc_spi_driver_init,mmc_blk_init,ocores_i2c_driver_init,input_init,"
    "drm_core_init,fbmem_init,leds_init,ata_init,init_scsi,init_mtd,"
    "mtdblock_tr_init,sifive_gpio_driver_init,jent_mod_init,init_jffs2_fs,"
    "init_squashfs_fs,ext4_init_fs,pcrypt_init,pci_driver_init,pci_sysfs_init,"
    "pci_proc_init,pci_hotplug_init,shpcd_init,switchtec_init,"
    "serial_pci_driver_init,exar_pci_driver_init,"
    "of_platform_serial_driver_init,sifive_serial_init,macb_driver_init,"
    "cavium_ptp_driver_init,net_failover_init,failover_init,uio_init,"
    "uio_pdrv_genirq_init,ehci_hcd_init,goldfish_rtc_init,"
    "gpio_poweroff_driver_init,gpio_restart_driver_init,"
    "restart_poweroff_driver_init,syscon_reboot_driver_init,"
    "syscon_poweroff_driver_init,sifive_edac_init,"
    "mmc_pwrseq_simple_driver_init,mmc_pwrseq_emmc_driver_init,sdhci_drv_init,"
    "sdhci_pltfm_drv_init,sdhci_cdns_driver_init,led_pwm_driver_init,"
    "timer_led_trigger_init,ledtrig_disk_init,heartbeat_trig_init,"
    "defon_led_trigger_init,netdev_led_trigger_init,esrt_sysfs_init,"
    "init_fat_fs,init_vfat_fs,init_nls_cp437,init_nls_iso8859_1,ovl_init,"
    "init_mqueue_fs,journal_init,deadline_init,kyber_init,throtl_init,"
    "blake2s_mod_init"
)
dts_lines = [
    "// Generated by build_netboot_asset.py - do not edit by hand.",
    "/dts-v1/;",
    '/include/ "g6lc-hyp8-platform.dtsi"',
    "/ {",
    "    chosen {",
    '        bootargs = "' + bootargs + '";',
    "        linux,initrd-start = <0x0 0x82000000>;",
    "        linux,initrd-end = <0x0 0x" + format(initrd_end, "x") + ">;",
    "    };",
    "};",
]
dts_text = chr(10).join(dts_lines) + chr(10)
out_dts = work / f"g6lc-hyp8-netboot-{tag}.dts"
out_dtb = work / f"g6lc-hyp8-netboot-{tag}.dtb"
out_dts.write_text(dts_text)
rc = subprocess.run(["dtc", "-I", "dts", "-O", "dtb", "-o", str(out_dtb), str(out_dts)],
                    capture_output=True, text=True, cwd=work)
if rc.returncode != 0:
    print(rc.stderr[-1500:])
    raise SystemExit("dtc compile failed")
print("ASSET_DTB", out_dtb, out_dtb.stat().st_size)
print("BOOTARGS", bootargs[:140])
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
        (ROOT / "verif/regress/remote/hyp8/g6lc-hyp8-platform.dtsi", "g6lc-hyp8-platform.dtsi"),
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
SRCMASTER=/opt/testharness/runs/hyp8-net-netprobe-packetfw16min37devmac/opensbi-src
SRC=$WORK/opensbi-src
OUT=$BASE/out-$TAG
BUILD=$OUT/opensbi-build
RUN=/opt/testharness/runs/fw1cpu-$TAG/output
mkdir -p "$OUT" "$BUILD" "$RUN"
export CROSS_COMPILE=/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-
test -f "$SRCMASTER/Makefile" || { echo "OPENSBI_SOURCE_MISSING $SRCMASTER"; exit 1; }
test -d "$SRC" || cp -a "$SRCMASTER" "$SRC"
if ! grep -q "ARIANE_PLIC_NUM_SOURCES 30" "$SRC/platform/fpga/ariane/platform.c" 2>/dev/null; then
  sed -i 's/#define ARIANE_PLIC_NUM_SOURCES[[:space:]]*3/#define ARIANE_PLIC_NUM_SOURCES 30/' "$SRC/platform/fpga/ariane/platform.c"
fi
if grep -q "^	fdt_fixups(fdt);" "$SRC/platform/fpga/ariane/platform.c" 2>/dev/null; then
  sed -i 's/^	fdt_fixups(fdt);/	(void)fdt;/' "$SRC/platform/fpga/ariane/platform.c"
fi
# The python patcher is idempotent by design and must run unconditionally:
# the source master is already partially patched, so gating it on the PLIC
# sed silently drops every newer patch (this bug hid --nolock-console in
# the netbootw9 build).
python3 "$WORK/patch_opensbi_probe.py" "$SRC" --no-boot-prints --fast-mem --fast-build --fast-fdt --nolock-console >>"$OUT/build.log" 2>&1 || { echo "OPENSBI_PROBE_PATCH_FAILED"; exit 1; }
make -C "$SRC" O="$BUILD" PLATFORM=fpga/ariane   FW_TEXT_START=0x80000000   FW_PAYLOAD_PATH="$WORK/Image-netboot-$TAG"   FW_FDT_PATH="$WORK/g6lc-hyp8-netboot-$TAG.dtb"   CROSS_COMPILE="$CROSS_COMPILE" OPENSBI_ALLOW_NO_PIE=y   PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei -j2 >"$OUT/build.log" 2>&1
cp "$BUILD/platform/fpga/ariane/firmware/fw_payload.elf" "$RUN/fw_payload.elf"
sha256sum "$RUN/fw_payload.elf" | awk '{print $1}' | tee "$RUN/firmware.sha256"
echo "FW_PAYLOAD_BUILT $RUN/fw_payload.elf"
""" % (work, args.tag)
    # The base64-in-argv transfer of this multi-KB script is mangled by the
    # Windows ssh argument concatenation; push it through the proxy's
    # stdin-streamed fallback instead.
    import tempfile
    with tempfile.NamedTemporaryFile("w", suffix=".sh", delete=False, newline="\n") as tf:
        tf.write(opensbi)
        tmp_script = Path(tf.name)
    r.push(tmp_script, f"{work}/build_fw.sh")
    tmp_script.unlink()
    p2 = r.run(
        f"bash {work}/build_fw.sh 2>&1 | tail -5",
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
