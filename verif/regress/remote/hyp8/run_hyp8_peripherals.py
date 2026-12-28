#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Replay the peripheral CI RTL benches on hyp8, independently of SoC attachment.

Run with --bundle FILE.tgz in the checkout, then unpack in an empty remote
testharness run and execute this script there with --jobs N. The bundle pins
the selected cases and the actual sources, not the reference APU. The four
Storamic config contract tests deliberately use their original SMT2 packages.
"""
import argparse
import concurrent.futures
import hashlib
import io
import json
import os
from pathlib import Path
import re
import runpy
import shlex
import subprocess
import tarfile


HYP = "build-platform/workspace/hyp"
VLT = Path("/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip")
GCC = Path("/opt/testharness/toolchains/gcc-16.2.0-znver4/bin")
RUNTIME_HASH = "1248bcd5fbaec2640ef0ef0422a54d948618bb154c0f16a881b78b09b47786a4"


def hyp_path(rel):
    return (rel.removeprefix("$ROOT/")
            .replace("corev_apu/", f"{HYP}/hyp_redesign_corev_apu_8fo4/corev_apu/", 1)
            .replace("g6lc_storamic/rtl/", f"{HYP}/hyp_redesign_storamic_8fo4/rtl/", 1))


def cases(root):
    for bus in ("can", "pcie", "usb", "net"):
        script = (root / f"verif/tb/{bus}/run-{bus}-ci.sh").read_text(encoding="utf-8")
        # Interpret only literal manifest lines, never execute the CI shell
        # (it selects Icarus and the functional/reference RTL by default).
        for line in script.splitlines():
            if not line.strip().startswith(("run ", "run_vlt ", "run_clockcomp ", "for tb in ")):
                continue
            kind, name, *args = shlex.split(line)
            flags = []
            if kind == "for":
                rtl = re.search(r'^RTL="([^"]+)"', script, re.M)[1].split()
                for tb in line.split(" in ")[1].split(";")[0].split():
                    yield bus, tb, tb, [], [*rtl, f"verif/tb/can/{tb}.sv"], f"PASS {tb}", None, None
                continue
            if name.startswith("$"):
                continue  # CAN's loop body, expanded above
            key = name
            if kind == "run_clockcomp":
                rx, inserts, drops = args
                name = "tb_g6lc_net_pcs64_clockcomp_loopback"
                key = f"{name}_{key}"
                args = shlex.split(re.search(r"local srcs=\((.*?)\)", script, re.S)[1])
                flags += [f"-GRX_HALF={rx}", f"-GEXPECT_INSERTS={inserts}", f"-GEXPECT_DROPS={drops}"]
            if kind == "run_vlt":
                key += "_native"
            elif bus == "net":
                flags.append("-DG6LC_NET_SRAM_BEHAVIORAL")
            # The Icarus CI labels these two tests by filename, but their
            # declared top names end in 6464. Keep the actual PASS markers.
            top = name + "64" if name in ("tb_g6lc_net_txq64", "tb_g6lc_net_virtio_port64") else name
            # The pinned fork localizes sticky flags separately in the timed
            # stimulus and the posedge monitor. Limit the opt-out to these TBs.
            if name in ("tb_g6lc_pcie_coding", "tb_g6lc_usb2_pkt_loopback", "tb_g6lc_usb3_link"):
                flags.append("-fno-localize")
            if name == "tb_g6lc_net_native_regs":
                # Preserve packed byte-count stimulus between consecutive beats.
                flags.append("--public-flat-rw")
            yield bus, key, top, flags, args, f"PASS {name}", None, None
    ci = runpy.run_path(str(root / "verif/tb/storamic/run_ci.py"))
    for key, top, flags, sources, marker, error, negative in ci["benches"](ci["LEVELS"].index("full")):
        if flags[:1] != ["--binary"]:
            flags = ci["SIM"] + flags
        paths = [Path(s).relative_to(root).as_posix() for s in sources]
        if key.startswith("map-"):
            # The hyp8 frontend factors lane and request checks out of memory.
            paths.insert(paths.index(ci["SRC"]["memory"]), "g6lc_storamic/rtl/frontend/g6lc_storamic_axi_decode.sv")
        yield "storamic", key, top, flags, paths, marker, error, negative


def bundle(dest):
    root = Path(__file__).resolve().parents[4]
    tests, files = {}, {}
    for bus, name, top, flags, sources, marker, error, neg in cases(root):
        key = f"{bus}-{name}"
        if key in tests or not re.fullmatch(r"[\w-]+", key):
            raise ValueError(key)
        paths = [hyp_path(s) for s in sources]
        for rel in paths:
            if not rel.endswith(".sv") or not (root / rel).resolve().is_relative_to(root):
                raise ValueError(rel)
            files[rel] = hashlib.sha256((root / rel).read_bytes()).hexdigest()
        tests[key] = dict(top=top, flags=flags, sources=paths, marker=marker, error=error, negative=neg)
    if {k.split("-")[0] for k in tests} != {"can", "net", "usb", "pcie", "storamic"}:
        raise ValueError("incomplete peripheral manifest")
    data = json.dumps(dict(tests=tests, files=files), indent=2).encode()
    with tarfile.open(dest, "x:gz") as tar:
        for rel in sorted(files):
            tar.add(root / rel, rel)
        tar.add(__file__, "run_hyp8_peripherals.py")
        entry = tarfile.TarInfo("manifest.json")
        entry.size = len(data)
        tar.addfile(entry, io.BytesIO(data))
    print(f"{len(tests)} tests, {len(files)} inputs, manifest sha256={hashlib.sha256(data).hexdigest()}")


def refused(rc, text, expected):
    # A later diagnostic must not conceal the first failing assertion.
    first = next((line for line in text.splitlines() if "%Error" in line), "")
    return (rc != 0 and "%Error:" in first and expected in first
            and not re.search(r"(?m)^(?:FAIL|ERROR|SKIP)\b", text))


def execute(key, case):
    out = Path("output") / key
    out.mkdir()
    flags = case["flags"]
    if flags[:1] != ["--binary"]:
        flags = ["--binary", "--timing", "--assert", "--threads", "1", "-j", "1", "-Wno-fatal", *flags]
    cmd = [str(VLT / "bin/verilator"), *flags, "--unroll-count", "256", "--unroll-stmts", "131072",
           "--output-split-cfuncs", "2000", "-CFLAGS", "-march=native -fno-semantic-interposition",
           "--top-module", case["top"], "--Mdir", str(out.resolve()), "-o", "sim", *case["sources"]]
    (out / "command.json").write_text(json.dumps(cmd))

    def run(stage, argv, timeout):
        log = out / (stage + ".log")
        with log.open("wb") as stream:
            rc = subprocess.run(argv, stdout=stream, stderr=subprocess.STDOUT, timeout=timeout).returncode
        (out / (stage + ".rc")).write_text(str(rc))
        return rc, log.read_text(errors="replace")

    try:
        rc, _ = run("build", cmd, 900)
        if rc:
            return "BUILD-FAIL"
        model = out / "sim"
        (out / "model.sha256").write_text(f"{hashlib.sha256(model.read_bytes()).hexdigest()}  sim\n")
        binary = str(model)
        rc, text = run("run", [binary], 120)
        if case["error"]:
            return "PASS-XERR" if refused(rc, text, case["error"]) and case["marker"] not in text else "FAIL"
        if (rc or not re.search(r"(?m)^" + re.escape(case["marker"]) + r"\b", text)
                or re.search(r"(?m)%Error|^(?:FAIL|ERROR|SKIP)\b", text)):
            return "FAIL"
        if case["negative"]:
            rc, text = run("negative", [binary, "+oracle_negative"], 120)
            if not refused(rc, text, case["negative"]):
                return "ORACLE-FAIL"
        return "PASS"
    except subprocess.TimeoutExpired:
        return "TIMEOUT"


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bundle", type=Path)
    ap.add_argument("--jobs", type=int, choices=range(1, 13), default=1)
    ap.add_argument("--only", nargs="+", help="explicit manifest keys for a focused rerun in a fresh directory")
    args = ap.parse_args()
    if args.bundle:
        bundle(args.bundle)
        return 0
    runtime = VLT / "runtime"
    manifest = Path("manifest.json").read_bytes()
    inputs = json.loads(manifest)
    if args.only:
        inputs["tests"] = {key: inputs["tests"][key] for key in args.only}
    for path, expected in [*inputs["files"].items(), (runtime / "include/verilated_funcs.h", RUNTIME_HASH)]:
        if hashlib.sha256(Path(path).read_bytes()).hexdigest() != expected:
            raise ValueError(f"input identity changed: {path}")
    os.environ.update(VERILATOR_ROOT=str(runtime), VPATH=f"{runtime}/include:{Path.cwd()}",
                      PATH=f"{VLT}/bin:{GCC}:/usr/local/bin:/usr/bin:/bin")
    out = Path("output")
    out.mkdir()
    identity = {str(p): hashlib.sha256(p.read_bytes()).hexdigest()
                for p in (VLT / "bin/verilator", VLT / "bin/verilator_bin",
                          runtime / "bin/verilator_bin", GCC / "g++", Path(__file__))}
    identity.update(manifest=hashlib.sha256(manifest).hexdigest(), runtime=RUNTIME_HASH)
    (out / "identity.json").write_text(json.dumps(identity, indent=2))
    results = {}
    with concurrent.futures.ThreadPoolExecutor(args.jobs) as pool:
        futures = {pool.submit(execute, key, case): key for key, case in inputs["tests"].items()}
        for future in concurrent.futures.as_completed(futures):
            key = futures[future]
            results[key] = future.result()
            print(key, results[key], flush=True)
            (out / "results.json").write_text(json.dumps(results, indent=2))
    return int(not results or any(r not in {"PASS", "PASS-XERR"} for r in results.values()))


if __name__ == "__main__":
    raise SystemExit(main())
