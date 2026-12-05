#!/usr/bin/env python3
"""Train hyp8-fast-gcc13-t2 PGO phase 1 on i64.elf, compile PGO phase 2 with GCC 13.3 (-j8),
and run controlled AB/BA/AB benchmark vs hyp8-mc-csrfix control & sentinel-r3 with exact 4-core RVFI."""
import hashlib, json, os, re, shutil, subprocess, time
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-fast-gcc13-t2/output/model")
PGO = M / "pgo"
ELF = Path("/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf")
CTL = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model/Variane_testharness")
R3 = Path("/tmp/clkskip-work/sentinel-r3/Variane_testharness")
OUT = Path("/tmp/clkskip-work/fast-gcc13-ab")
ANALYZER = Path("/tmp/clkskip-work/verif/regress/remote/analyze_objdump_hotpaths.py")

OUT.mkdir(parents=True, exist_ok=True)

def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for ch in iter(lambda: f.read(1 << 20), b""): h.update(ch)
    return h.hexdigest()

def main():
    t_all = time.time()
    # 1. Run instrumented phase-1 binary on i64.elf to generate fresh .gcda files
    tdir = OUT / "pgo_train"
    shutil.rmtree(tdir, ignore_errors=True)
    tdir.mkdir()
    shutil.rmtree(PGO, ignore_errors=True)
    PGO.mkdir(parents=True)
    print("[fast-gcc13] Training PGO phase-1 binary on i64.elf...", flush=True)
    t0 = time.time()
    with (tdir / "train.log").open("w") as lf:
        subprocess.run(
            [str(M / "Variane_testharness"), "+tohost_addr=0x80001000",
             "+debug_disable", "+max-cycles=200000", str(ELF)],
            cwd=str(tdir), stdout=lf, stderr=subprocess.STDOUT, check=True,
        )
    gcda = list(PGO.rglob("*.gcda"))
    print(f"[fast-gcc13] Training done in {time.time()-t0:.1f}s -> {len(gcda)} .gcda files!", flush=True)
    assert len(gcda) > 500, f"too few gcda files: {len(gcda)}"

    # 2. Switch Vg6lc_testharness.mk from -fprofile-generate to -fprofile-use, clean .o, rebuild -j8
    mk = M / "Vg6lc_testharness.mk"
    mk_txt = mk.read_text()
    use_flags = f"-fprofile-use={PGO} -fprofile-correction -fprofile-partial-training -Wno-missing-profile -Wno-coverage-mismatch"
    mk_p2 = re.sub(r"-fprofile-generate=\S+\s+-fprofile-update=atomic", use_flags, mk_txt)
    mk_p2 = re.sub(r"-fprofile-generate=\S+", use_flags, mk_p2)
    assert "-fprofile-use=" in mk_p2 and "-fprofile-generate=" not in mk_p2
    (M / "Vg6lc_testharness_pgo2.mk").write_text(mk_p2)

    # Remove old phase-1 .o and archive so every TU compiles with PGO phase-2
    for p in M.glob("*.o"):
        p.unlink()
    for p in (M / "Vg6lc_testharness__ALL.a", M / "Variane_testharness"):
        if p.exists():
            p.unlink()

    print("[fast-gcc13] Compiling PGO phase 2 with GCC 13.3 (-j8)...", flush=True)
    t_cc = time.time()
    env = os.environ.copy()
    env["PATH"] = "/usr/bin:/bin:" + env.get("PATH", "")
    env["VERILATOR_ROOT"] = "/opt/testharness/toolchains/verilator-v5.008-g6lc-350e57f2-wtd36acfe7-pgo/runtime"
    cmd = [
        "make", "-C", str(M), "-j8",
        "-f", "Vg6lc_testharness_pgo2.mk",
        "-f", "hyp8-packed-tiled/rules.mk",
        "CC=/usr/bin/gcc", "CXX=/usr/bin/g++", "LINK=/usr/bin/g++",
        "OPT_FAST=-O2", "OPT_SLOW=-O1", "OPT_GLOBAL=-O2",
        "Variane_testharness",
    ]
    with (M / "pgo-phase2.log").open("w") as lf:
        subprocess.run(cmd, env=env, stdout=lf, stderr=subprocess.STDOUT, check=True)
    cand = M / "Variane_testharness"
    print(f"[fast-gcc13] PGO phase 2 linked in {time.time()-t_cc:.1f}s -> {cand.stat().st_size:,} B "
          f"(vs ctl {CTL.stat().st_size:,} B, delta={(cand.stat().st_size - CTL.stat().st_size)/1048576:+.2f} MB)!", flush=True)

    # 3. Interleaved AB/BA/AB benchmark: ctl_na vs r3_na vs fast_gcc13 (exact 4-core RVFI!)
    order = [
        ("1_ctl", "ctl_na", CTL, ["+verilator+noassert"]),
        ("1_r3", "r3_na", R3, ["+verilator+noassert"]),
        ("1_fast", "fast_gcc13", cand, []),
        ("2_fast", "fast_gcc13", cand, []),
        ("2_r3", "r3_na", R3, ["+verilator+noassert"]),
        ("2_ctl", "ctl_na", CTL, ["+verilator+noassert"]),
        ("3_fast", "fast_gcc13", cand, []),
    ]
    runs = []
    ref_rvfi = None
    rvfi_exact = True
    for tag, arm, binary, extra in order:
        rd = OUT / f"run_{tag}"
        shutil.rmtree(rd, ignore_errors=True)
        rd.mkdir()
        pcsv = rd / "perf.csv"
        slog = rd / "sim.log"
        t0 = time.monotonic()
        with slog.open("w") as lf:
            subprocess.run(
                ["taskset", "-c", "2,4", "perf", "stat", "-x,", "-o", str(pcsv),
                 "-e", "instructions:u,cycles:u", "--",
                 str(binary), *extra, "+tohost_addr=0x80001000",
                 "+debug_disable", "+max-cycles=200000", str(ELF)],
                cwd=str(rd), stdout=lf, stderr=subprocess.STDOUT, check=True,
            )
        wall = time.monotonic() - t0
        insns = cycs = 0
        for ln in pcsv.read_text().splitlines():
            pts = ln.split(",")
            if len(pts) >= 3:
                if "instructions:u" in pts[2]: insns = int(pts[0])
                elif "cycles:u" in pts[2]: cycs = int(pts[0])
        rvfis = sorted(rd.glob("trace_rvfi_hart_*.dasm"))
        hashes = {f.name: sha256(f) for f in rvfis}
        if ref_rvfi is None: ref_rvfi = hashes
        elif hashes != ref_rvfi: rvfi_exact = False
        runs.append({
            "tag": tag, "arm": arm, "wall_s": round(wall, 4),
            "cyc_per_s": round(13257 / wall, 2),
            "instructions_u": insns, "cycles_u": cycs,
            "ipc": round(insns / cycs, 3) if cycs else 0,
            "rvfi_files": len(rvfis),
        })
        print(f"  [{tag:7s} {arm:10s}] wall={wall:6.2f}s ({13257/wall:7.1f} cyc/s) "
              f"insns={insns/1e9:6.2f}B cycs={cycs/1e9:6.2f}B ipc={insns/cycs:.2f} exact={rvfi_exact}", flush=True)

    # 4. SQLite objdump HOT comparison
    obj_cmp = None
    ctl_db = Path("/tmp/clkskip-work/mux-ab/ctl.db")
    if ANALYZER.is_file() and ctl_db.is_file():
        p = subprocess.run(
            ["python3", str(ANALYZER), "--elf", str(cand), "--db", str(OUT / "fast_gcc13.db"),
             "--compare", str(ctl_db), "--report", str(OUT / "compare.json")],
            capture_output=True, text=True,
        )
        if p.returncode == 0 and (OUT / "compare.json").is_file():
            obj_cmp = json.loads((OUT / "compare.json").read_text())

    summary = {
        "gcda_count": len(gcda),
        "cand_size": cand.stat().st_size,
        "cand_sha256": sha256(cand),
        "rvfi_exact": rvfi_exact,
        "runs": runs,
        "objdump_compare": obj_cmp,
        "total_elapsed_s": round(time.time() - t_all, 1),
    }
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("[fast-gcc13] ALL DONE ->", OUT / "summary.json", flush=True)


if __name__ == "__main__":
    main()
