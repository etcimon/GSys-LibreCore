#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Matched PGO+LTO+Lua qualification of stock vs fp-max VGSYS simulators on untrained holdouts."""
import argparse
import csv
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

from g6lc_hyp8_tuning import prepare
from g6lc_jit_lzc import (BASE, OWNERSHIP_DUMP, OWNERSHIP_RECEIPT, digest,
                          prepare_fma, resident_units)


TRAIN = ("ue_cpos_imm_copy_1", "ue_gpos_tri_1")
HOLDOUTS = (
    "ue_cpos_vec4arith_1",
    "ue_gpos_fsubocopy_1",
    "ue_cpos_compare_1",
    "ue_cpos_math450_1",
    "ue_cpos_xfer_big_1",
)
PREFIX = "Vtb_g6lc_apu_vgsys"


def sha256_file(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def llvm(*args):
    return subprocess.check_output(["llvm-config", *args], text=True).strip()


def stage_sources(model, owners, stage_dir, mode):
    for p in model.iterdir():
        if p.suffix in (".cpp", ".h", ".mk", ".dat"):
            shutil.copy2(p, stage_dir / p.name)
    if mode == "stock":
        return []

    fma_files = sorted(model.glob("*fma__pi15*__?.cpp"))
    rewrite = prepare_fma(fma_files, stage_dir, compact=True, resident=True)
    gen = resident_units(model, fma_files, stage_dir, rewrite, owners,
                         combined=True, groups=True, divider=True, max_sched=True)
    updated = gen("memo" if mode == "max_native" else "jitmemo")
    decl = ("#include \"fma.h\"\n#include <cstdlib>\n#include <cstdint>\n"
            "extern void (*g6lc_eval)(const void*, void*);\n"
            "extern uint64_t g6lc_calls, g6lc_hits;\n")
    for orig_path, text in updated.items():
        (stage_dir / orig_path.name).write_text(decl + text)

    if mode == "max_native":
        # Provide dummy link symbols for unused ORC externs in memo mode.
        (stage_dir / "Vtb_g6lc_apu_vgsys__main.cpp").write_text(
            "void (*g6lc_eval)(const void*, void*) = nullptr;\n"
            "unsigned long long g6lc_calls = 0, g6lc_hits = 0;\n"
            + (stage_dir / "Vtb_g6lc_apu_vgsys__main.cpp").read_text()
        )
        return []

    vroot = Path(os.environ["VERILATOR_ROOT"])
    bindir = Path(llvm("--bindir"))
    subprocess.run([bindir / "clang++", "-O3", "-march=native", "-std=c++17",
                    "-I", vroot / "include", "-I", vroot / "include/vltstd",
                    "-emit-llvm", "-c", "kernel.cpp", "-o", "full.bc"],
                   cwd=stage_dir, check=True)
    subprocess.run([bindir / "llvm-extract", "--func=g6lc_kernel", "--recursive",
                    "full.bc", "-o", "kernel.bc"], cwd=stage_dir, check=True)
    bc = (stage_dir / "kernel.bc").read_bytes()
    (stage_dir / "kernel_bc.h").write_text(
        "static const unsigned char kernel_bc[] = {" + ",".join(map(str, bc)) + "};\n"
    )
    cxx = os.environ["CXX"]
    llvm_flags = [f for f in llvm("--cxxflags").split() if f != "-D__STDC_FORMAT_MACROS"]
    engine = stage_dir.parent / "orc_engine.o"
    subprocess.run([cxx, "-O3", "-march=native", *llvm_flags, "-I", stage_dir,
                    "-DG6LC_FMA", "-c", Path(__file__).resolve().with_name("g6lc_jit_lzc.cpp"),
                    "-o", engine], check=True)
    libs = llvm("--ldflags", "--libs", "orcjit", "native", "bitreader").split()
    return [str(engine), *libs]


def build_pgo_arm(model, owners, tb, wrapper_src, plugin, out_dir, name, mode, jobs):
    cxx = Path(os.environ["CXX"]).resolve()
    ar = cxx.with_name("gcc-ar")
    ranlib = cxx.with_name("gcc-ranlib")
    if not ar.is_file() or not ranlib.is_file():
        raise FileNotFoundError("missing gcc-ar/gcc-ranlib next to CXX")

    with tempfile.TemporaryDirectory(prefix=f"pgo-{name}-", dir=out_dir) as tmp:
        attempt = Path(tmp)
        stage = attempt / "model"
        prof = attempt / "profile"
        stage.mkdir()
        prof.mkdir()
        (attempt / "compiler").write_text(str(cxx) + "\n")
        wrapper = attempt / "cxx.sh"
        shutil.copy2(wrapper_src, wrapper)
        wrapper.chmod(0o755)

        extra_ld = stage_sources(model, owners, stage, mode)

        # Apply the exact APU development Lua overlay (apu_vgsys_perf.lua + apu_pow2.lua).
        prev_dev = os.environ.get("APU_DEV_POW2")
        os.environ["APU_DEV_POW2"] = "1"
        try:
            summary = prepare(stage, plugin=plugin, prefix=PREFIX)
        finally:
            if prev_dev is None:
                os.environ.pop("APU_DEV_POW2", None)
            else:
                os.environ["APU_DEV_POW2"] = prev_dev

        if (summary.get("assertGuardHoists") != 506
                or summary.get("pow2I32") != 80
                or summary.get("companion", {}).get("plugin") != "apu_pow2.lua"):
            raise ValueError(f"unexpected Lua overlay summary for {name}: {summary}")

        perf_cflags = "-march=native -DVL_SIMD_PREFER_512 -fno-semantic-interposition"
        make_cmd = [
            "make", "-C", str(stage), "-f", f"{PREFIX}.mk",
            "-f", str(stage / "hyp8-packed-tiled/rules.mk"),
            f"-j{jobs}", "-B", "OBJCACHE=",
            f"CXX={wrapper}", f"LINK={wrapper}",
            f"AR={ar}", f"RANLIB={ranlib}",
            f"OPT_FAST=-O3 {perf_cflags}",
            "OPT_SLOW=-O1",
            f"OPT_GLOBAL=-O2 {perf_cflags}",
        ]
        if extra_ld:
            make_cmd.append("LIBS=" + " ".join(["-pthread", "-lpthread", "-latomic", *extra_ld]))

        env = dict(os.environ, CCACHE_DISABLE="1", OBJCACHE="")
        for k in ("GCOV_PREFIX", "GCOV_PREFIX_STRIP", "GCOV_ERROR_FILE"):
            env.pop(k, None)

        # Phase 1: profile-generate
        (attempt / "phase").write_text("generate")
        t0 = time.monotonic_ns()
        gen_res = subprocess.run(make_cmd, env=env, capture_output=True, text=True, check=True)
        gen_ns = time.monotonic_ns() - t0
        (out_dir / f"{name}-generate.log").write_text(gen_res.stdout + gen_res.stderr)

        # Phase 2: bounded training on disjoint training vectors
        train_ns = 0
        for vec in TRAIN:
            t1 = time.monotonic_ns()
            tr = subprocess.run([str(stage / "replay"), f"+vec={vec}", "+xf_ok"],
                                cwd=tb, env=env, capture_output=True, text=True, check=True, timeout=180)
            train_ns += time.monotonic_ns() - t1
            if not re.search(rf"^PASS tb_g6lc_apu_vgsys\b.*checks=[1-9]\d*", tr.stdout, re.M):
                raise ValueError(f"training vector {vec} failed on {name}")
            (out_dir / f"{name}-train-{vec}.log").write_text(tr.stdout)

        gcda = [p for p in prof.rglob("*.gcda") if p.stat().st_size > 0]
        if len(gcda) < 100:
            raise ValueError(f"insufficient gcov profiles for {name}: {len(gcda)}")

        # Phase 3: profile-use + LTO
        (attempt / "phase").write_text("use")
        env_use = dict(env, APU_PGO_USE_LTO="1")
        t2 = time.monotonic_ns()
        use_res = subprocess.run(make_cmd, env=env_use, capture_output=True, text=True, check=True)
        use_ns = time.monotonic_ns() - t2
        use_text = use_res.stdout + use_res.stderr
        (out_dir / f"{name}-use.log").write_text(use_text)
        if "PGO-CXX phase=use" not in use_text or "-flto=auto" not in use_text:
            raise ValueError(f"missing PGO/LTO flags in {name}")

        dest_bin = out_dir / name
        shutil.copy2(stage / "replay", dest_bin)
        shutil.copy2(stage / "hyp8-packed-tiled/manifest.json", out_dir / f"{name}-overlay.json")
        meta = dict(
            arm=name, mode=mode, binarySha256=sha256_file(dest_bin),
            profileCount=len(gcda), overlay=summary,
            generateNs=gen_ns, trainNs=train_ns, useNs=use_ns,
            trainingVectors=list(TRAIN),
        )
        print(name, meta["binarySha256"], "profiles=", len(gcda),
              "build_s=", round((gen_ns + train_ns + use_ns) / 1e9, 2), flush=True)
        return meta


def benchmark_holdouts(model, tb, out_dir, cpu):
    order = ["base", "pgo_stock", "pgo_max_orc", "pgo_max_native"]
    images = {
        "base": model / "replay",
        "pgo_stock": out_dir / "pgo_stock",
        "pgo_max_orc": out_dir / "pgo_max_orc",
        "pgo_max_native": out_dir / "pgo_max_native",
    }
    hashes = {k: sha256_file(v) for k, v in images.items()}
    if hashes["base"] != BASE:
        raise ValueError("baseline digest mismatch")

    bench_dir = out_dir / "holdouts"
    bench_dir.mkdir()
    for session in HOLDOUTS:
        if session in TRAIN:
            raise ValueError(f"holdout {session} overlaps training set")
        expected = None
        histogram = (b"ulp1=9 ulp2=0 maxulp=1 " if session == "ue_cpos_math450_1"
                     else b"ulp1=0 ulp2=0 maxulp=0 ")
        for idx, arm in enumerate(order + order[::-1]):
            prefix = bench_dir / f"{session}-{idx}-{arm}"
            stat_file = prefix.with_suffix(".stat")
            t0 = time.monotonic_ns()
            proc = subprocess.run(
                ["perf", "stat", "-x,", "-o", str(stat_file), "-e", "instructions:u,cycles:u",
                 "--", "taskset", "-c", str(cpu), str(images[arm]), f"+vec={session}"],
                cwd=tb, capture_output=True, check=True, timeout=180,
            )
            elapsed = time.monotonic_ns() - t0
            prefix.with_suffix(".log").write_bytes(proc.stdout)
            prefix.with_suffix(".stderr").write_bytes(proc.stderr)
            if expected is None:
                expected = proc.stdout
            elif proc.stdout != expected:
                raise ValueError(f"stdout mismatch on {prefix}")
            work = re.findall(rb"^PASS tb_g6lc_apu_vgsys cases=(\d+) checks=(\d+) cycles=(\d+)",
                              proc.stdout, re.M)
            if len(work) != 1 or min(map(int, work[0])) <= 0:
                raise ValueError(f"invalid PASS record on {prefix}")
            if b"PASS-COMPUTE " in proc.stdout and histogram not in proc.stdout:
                raise ValueError(f"unexpected ULP histogram on {prefix}")
            counters = {r[2]: int(r[0]) for r in csv.reader(stat_file.read_text().splitlines())
                        if len(r) > 2 and r[2] in ("instructions:u", "cycles:u")}
            init = re.findall(rb"init\+compile_ns=(\d+)", proc.stderr)
            if len(init) != int(arm == "pgo_max_orc"):
                raise ValueError(f"unexpected ORC init status on {prefix}")
            cycles = int(work[0][2])
            row = dict(
                session=session, index=idx, arm=arm, image=hashes[arm],
                stdout=digest(proc.stdout), cycles=cycles, elapsed_ns=elapsed,
                init_ns=int(init[0]) if init else 0,
                instructions=counters["instructions:u"],
                host_cycles=counters["cycles:u"],
            )
            prefix.with_suffix(".json").write_text(json.dumps(row) + "\n")
            print(session, arm, round(row["instructions"] / cycles, 1),
                  round(elapsed / 1e9, 3), round(cycles / (elapsed / 1e9), 0), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for key in ("model", "owners", "tb", "wrapper", "plugin", "out"):
        parser.add_argument(key, type=lambda p: Path(p).resolve())
    parser.add_argument("--cpu", type=int, required=True)
    parser.add_argument("--jobs", type=int, default=6)
    args = parser.parse_args()

    if (sha256_file(args.owners) != OWNERSHIP_DUMP
            or sha256_file(args.model.parent / "model.sha") != OWNERSHIP_RECEIPT
            or sha256_file(args.model / "replay") != BASE):
        raise ValueError("unreviewed model or ownership receipt")

    args.out.mkdir(exist_ok=True)
    builds = []
    for name, mode in (("pgo_stock", "stock"),
                       ("pgo_max_native", "max_native"),
                       ("pgo_max_orc", "max_orc")):
        existing = args.out / name
        if existing.is_file():
            overlay = json.loads((args.out / f"{name}-overlay.json").read_text())["summary"]
            builds.append(dict(arm=name, mode=mode, binarySha256=sha256_file(existing),
                               overlay=overlay, trainingVectors=list(TRAIN)))
            print(name, builds[-1]["binarySha256"], "reused", flush=True)
            continue
        builds.append(build_pgo_arm(args.model, args.owners, args.tb, args.wrapper,
                                    args.plugin, args.out, name, mode, args.jobs))
    (args.out / "pgo-builds.json").write_text(json.dumps(builds, indent=2) + "\n")
    benchmark_holdouts(args.model, args.tb, args.out, args.cpu)


if __name__ == "__main__":
    main()
