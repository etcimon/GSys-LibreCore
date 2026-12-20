#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Build an uncompressed newc initramfs overlay containing riscv64 Bun + suites.

Packages `/usr/bin/bun`, its transitive musl shared libraries (plus optional ICU
data), and the TypeScript validation suites (`netvalidate.ts`, `periphcheck.ts`,
`resumecheck.ts`) under `/etc/netvalidate/` into an external `bun-rootfs.cpio`
archive consumed by `verif/net/drv_netvalidate.sh` and `drv_minlinux_bun_4p.sh`.
"""
from __future__ import annotations

import argparse
import os
import shutil
import subprocess
from pathlib import Path

HERE = Path(__file__).resolve().parent
DEFAULT_SUITES = [
    HERE / "netvalidate.ts",
    HERE / "periphcheck.ts",
    HERE / "resumecheck.ts",
]


def needed_libs(elf_path: Path) -> list[str]:
    try:
        out = subprocess.run(
            ["readelf", "-d", str(elf_path)], capture_output=True, text=True, check=False
        ).stdout
        return [line.split("[", 1)[1].split("]")[0] for line in out.splitlines() if "NEEDED" in line]
    except OSError:
        return []


def find_sysroot_lib(sysroot: Path, name: str) -> tuple[str, Path] | None:
    for rel_dir in ("lib", "usr/lib"):
        cand = sysroot / rel_dir / name
        if cand.exists():
            return rel_dir, cand.resolve()
    return None


def write_newc_entry(name: str, data: bytes, mode: int, out) -> None:
    def field(v: int) -> bytes:
        return f"{v & 0xFFFFFFFF:08x}".encode("ascii")

    name_bytes = name.encode("utf-8") + b"\0"
    hdr = (
        b"070701"
        + field(0)
        + field(mode)
        + field(0)
        + field(0)
        + field(1)
        + field(0)
        + field(len(data))
        + field(0)
        + field(0)
        + field(0)
        + field(0)
        + field(len(name_bytes))
        + field(0)
    )
    out.write(hdr)
    out.write(name_bytes)
    out.write(b"\0" * ((4 - (len(hdr) + len(name_bytes)) % 4) % 4))
    out.write(data)
    out.write(b"\0" * ((4 - len(data) % 4) % 4))


def pack_stage_to_newc(stage: Path, out_cpio: Path) -> int:
    entries: list[tuple[Path, str]] = []
    for root, dirs, files in os.walk(stage):
        root_p = Path(root)
        for d in dirs:
            entries.append((root_p / d, "dir"))
        for f in files:
            entries.append((root_p / f, "file"))

    out_cpio.parent.mkdir(parents=True, exist_ok=True)
    with out_cpio.open("wb") as out:
        written: set[str] = set()
        for path, kind in sorted(entries, key=lambda item: item[0].relative_to(stage).as_posix()):
            rel = path.relative_to(stage).as_posix()
            parts = rel.split("/")
            for i in range(1, len(parts)):
                parent = "/".join(parts[:i])
                if parent not in written:
                    written.add(parent)
                    write_newc_entry(parent, b"", 0o040755, out)
            if rel in written:
                continue
            written.add(rel)
            if kind == "dir":
                write_newc_entry(rel, b"", 0o040755, out)
            else:
                data = path.read_bytes()
                is_exec = rel.startswith("usr/bin/") or os.access(path, os.X_OK)
                mode = 0o100755 if is_exec else 0o100644
                write_newc_entry(rel, data, mode, out)
        write_newc_entry("TRAILER!!!", b"", 0, out)
        out.write(b"\0" * ((4 - out.tell() % 4) % 4))
    return out_cpio.stat().st_size


def build_bun_rootfs(
    sysroot: Path,
    bun_bin: Path,
    stage: Path,
    out_cpio: Path,
    suites: list[Path],
) -> dict[str, int]:
    if not bun_bin.is_file():
        raise FileNotFoundError(f"Bun binary not found: {bun_bin}")

    shutil.rmtree(stage, ignore_errors=True)
    for sub in ("usr/bin", "lib", "usr/lib", "etc/netvalidate"):
        (stage / sub).mkdir(parents=True, exist_ok=True)

    dst_bun = stage / "usr/bin/bun"
    shutil.copy2(bun_bin, dst_bun)
    dst_bun.chmod(0o755)

    copied: dict[str, int] = {"usr/bin/bun": dst_bun.stat().st_size}
    if sysroot.is_dir():
        queue = needed_libs(bun_bin) + ["libc.musl-riscv64.so.1", "ld-musl-riscv64.so.1"]
        seen: set[str] = set()
        while queue:
            lib = queue.pop()
            if lib in seen:
                continue
            seen.add(lib)
            found = find_sysroot_lib(sysroot, lib)
            if found is None:
                continue
            rel_dir, real_src = found
            dst = stage / rel_dir / lib
            if not dst.exists():
                shutil.copy2(real_src, dst)
                copied[f"{rel_dir}/{lib}"] = real_src.stat().st_size
            for dep in needed_libs(real_src):
                if dep not in seen:
                    queue.append(dep)

        for icu_rel in ("usr/share/icu/74.2/icudt74l.dat",):
            icu_src = sysroot / icu_rel
            if icu_src.is_file():
                icu_dst = stage / icu_rel
                icu_dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(icu_src, icu_dst)
                copied[icu_rel] = icu_src.stat().st_size

    for suite in suites:
        if suite.is_file():
            dst = stage / "etc/netvalidate" / suite.name
            shutil.copy2(suite, dst)
            copied[f"etc/netvalidate/{suite.name}"] = suite.stat().st_size

    total = pack_stage_to_newc(stage, out_cpio)
    copied["_cpio_bytes"] = total
    return copied


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--sysroot", type=Path,
                    default=Path(os.environ.get("G6LC_MUSL_SYSROOT", "/opt/linux-sysroot-musl-riscv64")))
    ap.add_argument("--bun", type=Path,
                    default=Path(os.environ.get("G6LC_RISCV_BUN", "/opt/testharness/bun-riscv/bun-stripped")))
    ap.add_argument("--stage", type=Path, default=Path("/tmp/bun-rootfs-stage"))
    ap.add_argument("--out", type=Path,
                    default=Path(os.environ.get("EXT_INITRD", "/opt/testharness/bun-rootfs.cpio")))
    ap.add_argument("--suite", type=Path, action="append", dest="suites",
                    help="TypeScript suite to copy into /etc/netvalidate/ (repeatable)")
    args = ap.parse_args(argv)

    suites = args.suites if args.suites else DEFAULT_SUITES
    summary = build_bun_rootfs(args.sysroot, args.bun, args.stage, args.out, suites)
    print(f"cpio written {args.out} {summary['_cpio_bytes']} bytes")
    for k, sz in sorted((k, v) for k, v in summary.items() if k != "_cpio_bytes"):
        print(f"  {k}: {sz}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
