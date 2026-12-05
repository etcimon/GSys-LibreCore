#!/usr/bin/env python3
import hashlib, re, shutil, subprocess, time
from pathlib import Path

CTL = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model/Variane_testharness")
R3 = Path("/tmp/clkskip-work/sentinel-r3/Variane_testharness")
ELF64 = Path("/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf")
OUT = Path("/tmp/clkskip-work/r3_verify")
shutil.rmtree(OUT, ignore_errors=True)
OUT.mkdir(parents=True)

def sha256(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()

# 1. Apples-to-apples ABBA with +verilator+noassert on BOTH Control and R3 (i64.elf, 13,257 cycles)
print("=== 1. APPLES-TO-APPLES ABBA (+verilator+noassert on BOTH arms, i64.elf) ===", flush=True)
ref_rvfi = None
for idx, (label, binary) in enumerate([("ctl_na", CTL), ("r3_na", R3), ("r3_na", R3), ("ctl_na", CTL)]):
    d = OUT / f"abba_{idx}_{label}"
    d.mkdir()
    pcsv = d / "perf.csv"
    slog = d / "sim.log"
    t0 = time.monotonic()
    with slog.open("w") as lf:
        subprocess.run(
            ["taskset", "-c", "2,4", "perf", "stat", "-x,", "-o", str(pcsv),
             "-e", "instructions:u,cycles:u", "--",
             str(binary), "+verilator+noassert", "+tohost_addr=0x80001000",
             "+debug_disable", "+max-cycles=200000", str(ELF64)],
            cwd=str(d), stdout=lf, stderr=subprocess.STDOUT, check=True,
        )
    wall = time.monotonic() - t0
    insns = cycs = 0
    for ln in pcsv.read_text().splitlines():
        pts = ln.split(",")
        if len(pts) >= 3:
            if "instructions:u" in pts[2]: insns = int(pts[0])
            elif "cycles:u" in pts[2]: cycs = int(pts[0])
    hashes = {f.name: sha256(f) for f in sorted(d.glob("trace_rvfi_hart_*.dasm"))}
    if ref_rvfi is None: ref_rvfi = hashes
    exact = (hashes == ref_rvfi)
    print(f"  [{idx} {label:6s}] wall={wall:6.2f}s ({13257/wall:7.1f} cyc/s) "
          f"insns={insns/1e9:6.2f}B cycs={cycs/1e9:6.2f}B ipc={insns/cycs:.2f} rvfi_exact={exact}", flush=True)

# 2. Sustained 4-core workload (ITERS=256 -> ~53,000 cycles) on R3
cc = "/opt/testharness/toolchains/xpack-riscv-none-elf-gcc-14.2.0-3/bin/riscv-none-elf-gcc"
custom = "/opt/testharness/runs/hyp8-rfix131a-phantomprobe-aggregate-t2/output/source/verif/tests/custom"
elf256 = OUT / "i256.elf"
if Path(cc).is_file() and Path(custom).is_dir():
    subprocess.run(
        [cc, "-march=rv64imafdc_zicsr_zifencei", "-mabi=lp64d", "-mcmodel=medany", "-O2",
         "-nostdlib", "-nostartfiles", "-DITERS=256", "-T", f"{custom}/common/link_verilator.ld",
         "-o", str(elf256), f"{custom}/multicore/mc_multi_writer_line.S"],
        check=True,
    )
    print("\n=== 2. SUSTAINED 4-CORE RUN (ITERS=256, ~53k cycles) ===", flush=True)
    for label, binary in [("r3_na_256", R3), ("ctl_na_256", CTL)]:
        d = OUT / label
        d.mkdir()
        pcsv = d / "perf.csv"
        slog = d / "sim.log"
        t0 = time.monotonic()
        with slog.open("w") as lf:
            subprocess.run(
                ["taskset", "-c", "2,4", "perf", "stat", "-x,", "-o", str(pcsv),
                 "-e", "instructions:u,cycles:u", "--",
                 str(binary), "+verilator+noassert", "+tohost_addr=0x80001000",
                 "+debug_disable", "+max-cycles=300000", str(elf256)],
                cwd=str(d), stdout=lf, stderr=subprocess.STDOUT, check=True,
            )
        wall = time.monotonic() - t0
        insns = cycs = 0
        for ln in pcsv.read_text().splitlines():
            pts = ln.split(",")
            if len(pts) >= 3:
                if "instructions:u" in pts[2]: insns = int(pts[0])
                elif "cycles:u" in pts[2]: cycs = int(pts[0])
        # Extract final cycle from trace_rvfi_hart_00.dasm last line
        rv0 = (d / "trace_rvfi_hart_00.dasm").read_text().splitlines()
        last_cyc = int(re.search(r"cyc=(\d+)", rv0[-1]).group(1)) if rv0 and "cyc=" in rv0[-1] else 0
        if not last_cyc:
            # fallback: parse sim.log or trace_hart_0.dasm
            t0l = (d / "trace_hart_0.dasm").read_text().splitlines()
            if t0l:
                m = re.match(r"^\s*(\d+)", t0l[-1])
                if m: last_cyc = int(m.group(1))
        print(f"  [{label:10s}] cycles={last_cyc} wall={wall:6.2f}s ({last_cyc/wall if last_cyc else 0:7.1f} cyc/s) "
              f"insns={insns/1e9:6.2f}B cycs={cycs/1e9:6.2f}B ipc={insns/cycs:.2f}", flush=True)
    # Check 4-core RVFI exactness on i256
    h_r3 = {f.name: sha256(f) for f in sorted((OUT / "r3_na_256").glob("trace_rvfi_hart_*.dasm"))}
    h_ctl = {f.name: sha256(f) for f in sorted((OUT / "ctl_na_256").glob("trace_rvfi_hart_*.dasm"))}
    print(f"  i256 4-core RVFI byte-identical: {h_r3 == h_ctl} ({len(h_r3)} cores)", flush=True)
