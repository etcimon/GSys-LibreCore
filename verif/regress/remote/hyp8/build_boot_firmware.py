#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Build configuration-matched hyp8 firmware from pinned reference inputs.

The OpenSBI archive and the existing platform/toolchain recipes are frozen.
Only the DTB/profile changes; the strict supervisor payload and Linux payload
bytes are reused unchanged. This builds inputs; it never executes a CPU model.
"""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile


COMMIT = "455de672dd7c2aa1992df54dfb08dc11abbc1b1a"
ARCHIVE = "e81df11f64e47a8caf61c48f0ca61971ff61a04a85f00b69465f88be56a5c1a6"
PROTECTED = {
    "firmware/fw_base.S": "8cbdd52a8c5444cea34bafcfaa27ca3b69a678ed2b7d393f405a0f58bda1490d",
    "lib/sbi/sbi_init.c": "f8650ee7d2585a8c34b7c6693777538a74dc8a0e16ef769a7155f1c5a29a3d02",
    "lib/sbi/sbi_hsm.c": "23629418e90abc0a5871bf0d6121a59cde6e1d43bf962cad3edca7141f2506de",
    "platform/generic/platform.c": "bbaf1b5a6fe1117e59449e0017603ec5a898a188e1d133c4ec87b1dce4986e7c",
    "lib/utils/libfdt/fdt_ro.c": "164aa62cae3abacb8469c1859dc1985118b38a79ddc5e64afcbb40d3342da3ea",
}
PATCHES = {
    "patch_opensbi_nopie.py": "2aff89857e14be25e396e1b377a88223c104877641e16aa258383996635f8dae",
    "wrap_pie_flags.py": "6725aa5371021a9d0eb285d76532fbd0fd103a5fd743ebb407ad641b9d4202ce",
    "patch_opensbi_g6lc_clint.py": "911838df48f730b9f00ed9606460b7452059f755bbb61c905eec6855d41c960f",
}
DTBS = {
    "g6lc-hyp8-smt2.dtb": "c4519b15ac81fc124ff6a6b7ab78e543b611493100cf5ae02706683d3adacb5e",
    "g6lc-hyp8-linux.dtb": "a0fb8177dd3746c53d0ef593ead00e5e59b1bbc17cc76b7f9beb2a1a176e6c17",
    "g6lc-hyp8-smt2-linux.dtb": "daae804ba8017ed2becf6166b32bae061a84bbc14028b4a3beae4c28dbd43891",
    "g6lc-hyp8-mc-linux.dtb": "5d669e1a150d29ffb8c2be4d2c61c04deb7d568699039c7740cb4e1ad7d75d02",
    "g6lc-hyp8-mc.dtb": "ac9010142e6190ead843de038bbc2a744b51b363afbd6c8747e15b3b4b93b0dc",
}
STRICT_ELF = "7e4142ac43378329957c1a7f270a1c426d85f08caa32adcc3ea7a9fa62647b78"
STRICT_BINARY = "2b7cdc0495bd00e5a814d5316ae4708229967065131d3e4f3fdffdde95584016"
LINUX_SOURCE = Path("/opt/testharness/runs/linux-payload-l1s2/payload.bin")
LINUX_BINARY = "09984642c71d7f2d8cfc503cad6dc482fbcecf7cbaec3a513864f39a1387ee58"
NET_PORTS = int(os.environ.get("HYP8_NET_PORTS", "1"))
# USB/xHCI controller count and PCIe host count for the first-party
# subsystem windows documented in architecture/uncore/g6lc-usb-subsystem.md
# and g6lc-pcie-subsystem.md. Default 0 keeps the pinned DTB hashes intact;
# witness runs that integrate the subsystems opt in explicitly.
USB_CTRLS = int(os.environ.get("G6LC_USB_CTRLS", "0"))
PCIE_HOSTS = int(os.environ.get("G6LC_PCIE_HOSTS", "0"))
if NET_PORTS < 1 or NET_PORTS > 8:
    raise ValueError("HYP8_NET_PORTS must match the hardware NetNumPorts range 1..8")
CROSS = "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-"


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def require_hash(path, expected):
    actual = sha(path)
    if actual != expected:
        raise ValueError(f"input identity changed: {path}: {actual} != {expected}")


def main():
    data = Path(os.environ["TH_DATA_DIR"])
    out = Path(os.environ["TH_OUT_DIR"])
    source = out / "opensbi"
    inputs = out / "inputs"
    inputs.mkdir(exist_ok=True)
    report = {
        "schema": "hyp8-firmware-build.v1",
        "upstreamCommit": COMMIT,
        "archiveSha256": ARCHIVE,
        "protectedSources": PROTECTED,
        "recipeHashes": PATCHES,
        "runnerSha256": sha(Path(__file__)),
        "compilerSha256": sha(Path(CROSS + "gcc")),
        "profiles": {},
        "execution": "not run",
    }

    def pick(name):
        found = [p for p in data.rglob(name) if p.is_file()]
        if len(found) != 1:
            raise ValueError(f"expected one {name}, found {len(found)}")
        return found[0]

    def command(argv, log, timeout=900):
        with (out / log).open("w") as stream:
            completed = subprocess.run(argv, stdout=stream,
                                       stderr=subprocess.STDOUT,
                                       timeout=timeout)
        if completed.returncode:
            raise RuntimeError(f"command failed rc={completed.returncode}: {log}")

    archive = pick("hyp8-opensbi-455de672.tar")
    require_hash(archive, ARCHIVE)
    if source.exists():
        raise RuntimeError("source directory already exists; use a fresh run tag")
    source.mkdir()
    with tarfile.open(archive) as packed:
        packed.extractall(source, filter="data")
    for name, expected in PROTECTED.items():
        require_hash(source / name, expected)
    before = {str(p.relative_to(source)): sha(p)
              for p in source.rglob("*") if p.is_file()}
    for name, expected in PATCHES.items():
        recipe = pick(name)
        require_hash(recipe, expected)
        target = source if name == "patch_opensbi_g6lc_clint.py" else source / "Makefile"
        command([sys.executable, str(recipe), str(target)], name + ".log", 60)
    for name, expected in PROTECTED.items():
        require_hash(source / name, expected)
    after = {str(p.relative_to(source)): sha(p)
             for p in source.rglob("*") if p.is_file()}
    report["platformSourceDelta"] = {
        name: {"before": before.get(name), "after": value}
        for name, value in after.items() if before.get(name) != value}
    report["patchedSourceHashes"] = after

    strict_elf = pick("payload.elf")
    require_hash(strict_elf, STRICT_ELF)
    shutil.copy2(strict_elf, inputs / "strict-payload.elf")
    command([CROSS + "objcopy", "-O", "binary", str(inputs / "strict-payload.elf"),
             str(inputs / "strict-payload.bin")], "strict-objcopy.log", 60)
    require_hash(inputs / "strict-payload.bin", STRICT_BINARY)
    require_hash(LINUX_SOURCE, LINUX_BINARY)
    shutil.copy2(LINUX_SOURCE, inputs / "linux-payload.bin")
    require_hash(inputs / "linux-payload.bin", LINUX_BINARY)
    dtc = shutil.which("dtc")
    if not dtc:
        raise RuntimeError("dtc is required to compile the pinned hyp8 DTS inputs")
    report["dtcSha256"] = sha(Path(dtc))
    report["netPorts"] = NET_PORTS

    # The hardware aperture contains one independent virtio-mmio slot every
    # 0x200 bytes beginning at 0x3000_8000. Generate the matching node count
    # rather than hard-coding a one-port router/switch composition. PLIC
    # sources 12..19 correspond to per-port irq_sources[11..18] in RTL.
    any_dts = pick("g6lc-hyp8-linux.dts")
    dts_src = inputs / "dts-src"
    dts_src.mkdir(exist_ok=True)
    for candidate in any_dts.parent.glob("g6lc-hyp8*.dts*"):
        shutil.copy2(candidate, dts_src / candidate.name)
    platform = dts_src / "g6lc-hyp8-platform.dtsi"
    text = platform.read_text()
    old_node = """        virtio_mmio@30008000 {
            compatible = "virtio,mmio";
            reg = <0x0 0x30008000 0x0 0x200>;
            interrupt-parent = <&PLIC0>;
            interrupts = <12>;
        };
"""
    nodes = []
    for port in range(NET_PORTS):
        nodes.append(f"""        virtio_mmio@{0x30008000 + port * 0x200:x} {{
            compatible = "virtio,mmio";
            reg = <0x0 0x{0x30008000 + port * 0x200:x} 0x0 0x200>;
            interrupt-parent = <&PLIC0>;
            interrupts = <{12 + port}>;
        }};
""")
    if old_node not in text:
        raise RuntimeError("platform virtio-mmio template block not found")
    platform.write_text(text.replace(old_node, "".join(nodes), 1))

    # First-party USB/PCIe subsystem nodes. Windows per the architecture
    # contracts: xHCI controllers at 0x6000_0000 stride 0x4000, wired to
    # hardware irq_sources[16+i] which the PLIC numbering exposes as
    # interrupts <17+i> (irq_sources[0] is PLIC source 1: UART); PCIe host
    # ECAM at
    # 0x6100_0000 with the 32-bit MMIO aperture at 0x7000_0000-0x7FFF_FFFF
    # and the 64-bit prefetchable aperture at 0x4_0000_0000.
    if USB_CTRLS or PCIE_HOSTS:
        text = platform.read_text()
        extra = []
        for ctrl in range(USB_CTRLS):
            extra.append(f"""        usb@{0x60000000 + ctrl * 0x4000:x} {{
            compatible = "generic-xhci";
            reg = <0x0 0x{0x60000000 + ctrl * 0x4000:x} 0x0 0x4000>;
            interrupt-parent = <&PLIC0>;
            interrupts = <{17 + ctrl}>;
            usb3-lpm-capable;
        }};
""")
        for host in range(PCIE_HOSTS):
            ecam = 0x61000000 + host * 0x1000000
            extra.append(f"""        pcie@{ecam:x} {{
            compatible = "pci-host-ecam-generic";
            device_type = "pci";
            reg = <0x0 0x{ecam:x} 0x0 0x1000000>;
            bus-range = <0x0 0xf>;
            #address-cells = <3>;
            #size-cells = <2>;
            // hardware contract: pci bus address = cpu - 0x6200_0000 (the
            // aperture begins above the 16 MiB ECAM region inside the
            // contiguous 256 MiB window at 0x6100_0000). 32-bit mem space
            // cpu 0x6200_0000-0x69FF_FFFF maps to pci 0x0-0x7FF_FFFF.
            ranges = <0x02000000 0x0 0x00000000 0x0 0x62000000 0x0 0x08000000>;
            // MSI doorbell gateway node joins when the fabric integration
            // lands; endpoints on modern Linux use MSI/MSI-X regardless.
        }};
""")
        marker = "        uart@10000000 {"
        if marker not in text:
            raise RuntimeError("platform uart template block not found")
        platform.write_text(text.replace(marker, "".join(extra) + marker, 1))
        report["usbCtrls"] = USB_CTRLS
        report["pcieHosts"] = PCIE_HOSTS

    actual_dtbs = {}
    for name, expected in DTBS.items():
        dts = dts_src / name.replace(".dtb", ".dts")
        dtb = inputs / name
        command([dtc, "-i", str(dts_src), "-I", "dts", "-O", "dtb",
                 "-o", str(dtb), str(dts)], name + ".dtc.log", 60)
        actual_dtbs[name] = sha(dtb)
        if NET_PORTS == 1:
            require_hash(dtb, expected)
    report["dtbSha256"] = actual_dtbs

    profiles = (
        ("strict-smt2", 1, 2, "g6lc-hyp8-smt2.dtb", "strict-payload.bin"),
        ("linux-scalar", 1, 1, "g6lc-hyp8-linux.dtb", "linux-payload.bin"),
        ("linux-smt2", 1, 2, "g6lc-hyp8-smt2-linux.dtb", "linux-payload.bin"),
        ("linux-mc", 4, 2, "g6lc-hyp8-mc-linux.dtb", "linux-payload.bin"),
        ("strict-mc", 4, 2, "g6lc-hyp8-mc.dtb", "strict-payload.bin"),
    )
    for name, cores, threads, dtb, payload in profiles:
        build = out / f"build-{name}"
        argv = [
            "make", "-C", str(source), f"O={build}", "PLATFORM=generic",
            "FW_TEXT_START=0x80000000", "FW_PAYLOAD_OFFSET=0x200000",
            # r70: the generic platform's default FW_PAYLOAD_FDT_ADDR (0x82200000)
            # sits 32 MiB into the 63 MiB Linux payload at 0x80200000, so the
            # fw_base.S FDT relocation overwrote the kernel image (r40 UART:
            # "Next Arg1: 0x82200000"). 0x88000000 is clear of every payload
            # and inside the 256 MiB memory node.
            "FW_PAYLOAD_FDT_ADDR=0x88000000",
            f"FW_PAYLOAD_PATH={inputs / payload}", f"FW_FDT_PATH={inputs / dtb}",
            f"CROSS_COMPILE={CROSS}", "OPENSBI_ALLOW_NO_PIE=y",
            "PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei", "-j2",
        ]
        record = {
            "harts": cores * threads, "cores": cores, "dtbSha256": actual_dtbs[dtb],
            "payloadSha256": sha(inputs / payload), "command": argv,
            "status": "building",
        }
        report["profiles"][name] = record
        (out / "firmware-build.json").write_text(json.dumps(report, indent=2) + "\n")
        command(argv, f"build-{name}.log")
        elf = build / "platform/generic/firmware/fw_payload.elf"
        if NET_PORTS == 1:
            require_hash(inputs / dtb, DTBS[dtb])
        for protected, expected in PROTECTED.items():
            require_hash(source / protected, expected)
        record.update(status="built", firmware=str(elf), firmwareSha256=sha(elf))
    report["status"] = "built-not-executed"
    (out / "firmware-build.json").write_text(json.dumps(report, indent=2) + "\n")
    print("HYP8_FIRMWARE_BUILT_NOT_EXECUTED")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
