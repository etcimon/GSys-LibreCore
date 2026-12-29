#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Build a verified MC8 4-core/8-hart OpenWrt + RV64 Bun firmware image.

Promoted from the part7s remote asset builder. Combines a verified 8-hart MC8
DTB, an OpenWrt initramfs, the pinned riscv64-musl Bun runtime and libraries,
and the in-guest TypeScript suites (netvalidate.ts, periphcheck.ts,
resumecheck.ts) into an OpenSBI fw_payload.elf with full SHA-256 and alignment
verification. Does not execute any simulation.
"""
import argparse
import hashlib
import json
import shutil
import stat
import subprocess
import sys
from pathlib import Path


IMAGE = 0x80200000
INITRD = 0x84000000
FDT = 0x89000000
DEFAULT_BASE = "/opt/testharness/runs/hyp8-w16-part7l-fw-mc8-a1/output"
DEFAULT_ROOTFS = "/opt/testharness/smt2pkg/initramfs_data.align8.cpio"
DEFAULT_CROSS = "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-"


def sha(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def require(ok: bool, why: str) -> None:
    if not ok:
        raise ValueError(why)


def cells(dtb: Path, node: str, prop: str) -> list[int]:
    text = subprocess.check_output(["fdtget", "-t", "x", str(dtb), node, prop], text=True)
    return [int(n, 16) for n in text.split()]


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--base-output", default=DEFAULT_BASE, help="prior MC8 firmware output dir with linux-payload.bin, DTB, and opensbi/")
    ap.add_argument("--rootfs", default=DEFAULT_ROOTFS, help="aligned OpenWrt base initramfs cpio")
    ap.add_argument("--scripts-dir", default=".", help="directory holding inject_initramfs_init.py, netvalidate_init.sh, and *.ts")
    ap.add_argument("--out", default="output", help="fresh output directory (must not exist)")
    ap.add_argument("--cross-compile", default=DEFAULT_CROSS)
    ap.add_argument("--jobs", type=int, default=2)
    ap.add_argument("--expect-payload-sha", default=None)
    ap.add_argument("--expect-dtb-sha", default=None)
    ap.add_argument("--expect-rootfs-sha", default=None)
    return ap.parse_args()


def main() -> int:
    args = parse_args()
    here = Path(args.scripts_dir).resolve()
    sys.path.insert(0, str(here))
    from inject_initramfs_init import build_newc, parse_newc  # noqa: E402

    base_dir = Path(args.base_output).resolve()
    rootfs = Path(args.rootfs).resolve()
    out = Path(args.out).resolve()
    payload = base_dir / "inputs/linux-payload.bin"
    dtb_src = base_dir / "inputs/g6lc-hyp8-mc-linux.dtb"
    if args.expect_payload_sha:
        require(sha(payload) == args.expect_payload_sha, "kernel/Bun identity mismatch")
    if args.expect_dtb_sha:
        require(sha(dtb_src) == args.expect_dtb_sha, "MC8 DTB identity mismatch")
    if args.expect_rootfs_sha:
        require(sha(rootfs) == args.expect_rootfs_sha, "OpenWrt rootfs identity mismatch")

    out.mkdir(parents=False, exist_ok=False)
    dtb = out / "mc8.dtb"
    shutil.copyfile(dtb_src, dtb)
    require(cells(dtb, "/chosen", "linux,initrd-start") == [0, INITRD], "initrd start")
    require(cells(dtb, "/memory@80000000", "reg") == [0, 0x80000000, 0, 0x10000000], "RAM size")
    for i in range(8):
        hart = f"/cpus/cpu@{i}"
        node = f"/cpus/cpu-map/cluster0/core{i // 2}/thread{i % 2}"
        require(cells(dtb, hart, "reg") == [i] and cells(dtb, node, "cpu") == cells(dtb, hart, "phandle"), node)
    for node, addr in [("virtio_mmio", 0x30008000), ("usb", 0x60000000), ("pcie", 0x61000000)]:
        require(cells(dtb, f"/soc/{node}@{addr:x}", "reg")[:2] == [0, addr], node)

    raw = payload.read_bytes()
    require(raw[48:53] == b"RISCV" and int.from_bytes(raw[16:24], "little") <= INITRD - IMAGE, "kernel bounds")
    items, _ = parse_newc(raw[INITRD - IMAGE:])
    donor = {e["name"]: e for e in items}
    subprocess.run(
        [
            sys.executable,
            str(here / "inject_initramfs_init.py"),
            "--cpio",
            str(rootfs),
            "--init",
            str(here / "netvalidate_init.sh"),
            "--ensure-kmsg",
            "--out",
            str(out / "base.cpio"),
        ],
        check=True,
    )
    original, _ = parse_newc((out / "base.cpio").read_bytes())
    entries = {e["name"]: e for e in original[:-1]}
    require(len(entries) == len(original) - 1, "duplicate cpio entries")
    require(b"OpenWrt" in entries["etc/openwrt_release"]["data"], "not OpenWrt")
    ino = max(e["vals"][0] for e in original)

    def add(name: str, entry: dict) -> None:
        nonlocal ino
        require(name not in entries, name)
        ino += 1
        vals = list(entry["vals"])
        vals[0] = ino
        entries[name] = dict(entry, vals=vals, name=name)

    for name, e in donor.items():
        if name.startswith(("usr/lib/", "lib/")) or name in (
            "usr/bin/bun",
            "etc/netvalidate",
            "etc/netvalidate/expect_ports",
            "etc/netvalidate/speeds.json",
        ):
            if name not in entries:
                add(name, e)
    for name in ("netvalidate.ts", "periphcheck.ts", "resumecheck.ts"):
        add(
            "etc/netvalidate/" + name,
            dict(donor["etc/netvalidate/netvalidate.ts"], data=(here / name).read_bytes()),
        )
    bun = entries["usr/bin/bun"]["data"]
    require(bun[:6] == b"\x7fELF\x02\x01" and bun[18:20] == b"\xf3\x00", "not RV64 Bun")
    newc = build_newc([*entries.values(), original[-1]])
    restored, _ = parse_newc(newc)
    require(len(restored) == len(entries) + 1, "initramfs size")
    for e in restored[:-1]:
        require(entries[e["name"]]["data"] == e["data"], e["name"])
        if stat.S_ISREG(e["vals"][1]) and e["data"]:
            require(e["data_start_mod8"] == 0, e["name"])
    end = INITRD + len(newc)
    require(end < FDT, "initramfs/FDT overlap")
    subprocess.run(
        ["fdtput", "-t", "x", str(dtb), "/chosen", "linux,initrd-end", "0", f"{end:x}"],
        check=True,
    )
    require(cells(dtb, "/chosen", "linux,initrd-end") == [0, end], "initrd end")
    (out / "payload.bin").write_bytes(raw[: INITRD - IMAGE] + newc)

    base_meta = json.loads((base_dir / "firmware.json").read_bytes())
    sbi = out / "opensbi"
    shutil.copytree(base_dir / "opensbi", sbi)
    require(
        {p.relative_to(sbi).as_posix(): sha(p) for p in sbi.rglob("*") if p.is_file()}
        == base_meta["opensbiFiles"],
        "OpenSBI input mismatch",
    )
    cmd = [
        "make",
        "-C",
        str(sbi),
        f"O={out}/build",
        "PLATFORM=generic",
        "FW_TEXT_START=0x80000000",
        "FW_PAYLOAD_OFFSET=0x200000",
        f"FW_PAYLOAD_FDT_ADDR={FDT:#x}",
        f"FW_PAYLOAD_PATH={out}/payload.bin",
        f"FW_FDT_PATH={dtb}",
        f"CROSS_COMPILE={args.cross_compile}",
        "OPENSBI_ALLOW_NO_PIE=y",
        "PLATFORM_RISCV_ISA=rv64imafdc_zicsr_zifencei",
        f"-j{args.jobs}",
    ]
    subprocess.run(cmd, check=True)
    fw = out / "build/platform/generic/firmware/fw_payload.elf"
    require((out / "payload.bin").read_bytes() in fw.read_bytes(), "firmware payload not embedded")
    result = dict(
        argv=cmd,
        firmware=str(fw),
        firmwareSha256=sha(fw),
        base=base_meta["firmwareSha256"],
        dtb=sha(dtb),
        rootfs=sha(rootfs),
        initrdEnd=hex(end),
        cores=4,
        harts=8,
        entries=len(entries),
        scripts={p.name: sha(p) for p in here.iterdir() if p.suffix in (".ts", ".sh", ".py")},
    )
    (out / "asset.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    print("MC8_BUN_ASSET_BUILT_NOT_EXECUTED", result["firmwareSha256"])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
