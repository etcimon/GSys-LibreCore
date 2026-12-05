#!/usr/bin/env python3
"""Compile the 878 Lua-transformed TUs in /tmp/clkskip-work/sentinel-ab/src,
relink a private Variane_testharness, run interleaved AB/BA/AB on i64.elf with
exact 4-core RVFI verification, and run SQLite objdump HOT comparison."""
import concurrent.futures, hashlib, json, re, shutil, subprocess, time
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
OUT = Path("/tmp/clkskip-work/sentinel-ab")
SRC = OUT / "src"
OBJ = OUT / "obj"
ELF = Path("/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf")
ANALYZER = Path("/tmp/clkskip-work/verif/regress/remote/analyze_objdump_hotpaths.py")

OBJ.mkdir(parents=True, exist_ok=True)


def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    t0_all = time.time()
    log_text = (M / "pgo-phase2.log").read_text(errors="replace")
    m_cc = re.search(
        r"^(?:ccache\s+)?(/opt/testharness/toolchains/gcc-[^\n]+?)\s+-c\s+-o\s+"
        r"Vg6lc_testharness_g6lc_core__pi37__DepSet_h53a8106c__111\.o\s+\S+$",
        log_text, re.M,
    )
    assert m_cc, "could not find compile template in pgo-phase2.log"
    cc_prefix = re.sub(r"\s+-MMD\b", "", m_cc.group(1))
    cc_prefix = cc_prefix.replace(" -I. ", f" -I{SRC} -I. ", 1)

    m_ld = re.search(
        r"^(/opt/testharness/toolchains/gcc-[^\n]+?Vg6lc_testharness__ALL\.a[^\n]+?-o\s+Variane_testharness)$",
        log_text, re.M,
    )
    assert m_ld, "could not find link command in pgo-phase2.log"
    ld_cmd = m_ld.group(1)

    rewritten = sorted(p.stem for p in SRC.glob("*.cpp"))
    print(f"[sentinel-ab] compiling {len(rewritten)} Lua-transformed TUs (-j6)...", flush=True)
    t_cc = time.time()

    def compile_one(name):
        obj_p = OBJ / f"{name}.o"
        cmd = f"{cc_prefix} -c -o {obj_p} {SRC}/{name}.cpp"
        p = subprocess.run(cmd, shell=True, cwd=str(M), capture_output=True, text=True)
        if p.returncode != 0:
            return (name, p.returncode, p.stderr[-800:])
        return (name, 0, "")

    failures = []
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        for name, rc, err in ex.map(compile_one, rewritten):
            done += 1
            if rc != 0:
                failures.append((name, rc, err))
                if len(failures) <= 5:
                    print(f"  [FAIL] {name}: {err}", flush=True)
            elif done % 100 == 0 or done == len(rewritten):
                print(f"  compiled {done}/{len(rewritten)} ({time.time()-t_cc:.1f}s)", flush=True)

    if failures:
        print(f"[sentinel-ab] ABORT: {len(failures)} compile failures", flush=True)
        raise SystemExit(2)

    cand_a = OUT / "Vg6lc_testharness__ALL.a"
    shutil.copy2(M / "Vg6lc_testharness__ALL.a", cand_a)
    o_files = [str(OBJ / f"{n}.o") for n in rewritten]
    for i in range(0, len(o_files), 100):
        subprocess.run(["ar", "r", str(cand_a), *o_files[i:i+100]], check=True)
    subprocess.run(["ranlib", str(cand_a)], check=True)

    cand_bin = OUT / "Variane_testharness"
    ld_cand = ld_cmd.replace("Vg6lc_testharness__ALL.a", str(cand_a)).replace(
        "-o Variane_testharness", f"-o {cand_bin}"
    )
    subprocess.run(ld_cand, shell=True, cwd=str(M), check=True)
    ctl_bin = M / "Variane_testharness"
    print(f"[sentinel-ab] linked {cand_bin} ({cand_bin.stat().st_size:,} B vs ctl {ctl_bin.stat().st_size:,} B, "
          f"delta={(cand_bin.stat().st_size - ctl_bin.stat().st_size)/1048576:+.2f} MB)", flush=True)

    # Interleaved AB / BA / AB timing + perf stat + exact 4-core RVFI verification
    order = [("1A", "A", ctl_bin), ("1B", "B", cand_bin),
             ("2B", "B", cand_bin), ("2A", "A", ctl_bin),
             ("3A", "A", ctl_bin), ("3B", "B", cand_bin)]
    runs = []
    ref_rvfi = None
    rvfi_exact = True
    for tag, arm, binary in order:
        rdir = OUT / f"run_{tag}"
        shutil.rmtree(rdir, ignore_errors=True)
        rdir.mkdir()
        perf_csv = rdir / "perf.csv"
        sim_log = rdir / "sim.log"
        cmd = [
            "taskset", "-c", "2,4",
            "perf", "stat", "-x,", "-o", str(perf_csv),
            "-e", "instructions:u,cycles:u", "--",
            str(binary),
            "+tohost_addr=0x80001000", "+debug_disable", "+max-cycles=200000",
            str(ELF),
        ]
        t0 = time.monotonic()
        with sim_log.open("w") as lf:
            proc = subprocess.run(cmd, cwd=str(rdir), stdout=lf, stderr=subprocess.STDOUT)
        wall = time.monotonic() - t0
        if proc.returncode != 0:
            raise RuntimeError(f"run {tag} failed rc={proc.returncode}")
        insns = cycs = None
        for ln in perf_csv.read_text().splitlines():
            parts = ln.split(",")
            if len(parts) >= 3:
                if "instructions:u" in parts[2]:
                    insns = int(parts[0])
                elif "cycles:u" in parts[2]:
                    cycs = int(parts[0])
        rvfis = sorted(rdir.glob("trace_rvfi_hart_*.dasm"))
        hashes = {f.name: sha256(f) for f in rvfis}
        if ref_rvfi is None:
            ref_rvfi = hashes
        elif hashes != ref_rvfi:
            rvfi_exact = False
        cyc_sim = 13257
        runs.append({
            "tag": tag, "arm": arm, "wall_s": round(wall, 4),
            "cyc_per_s": round(cyc_sim / wall, 2),
            "instructions_u": insns, "cycles_u": cycs,
            "rvfi_files": len(rvfis),
        })
        print(f"  [{tag}] wall={wall:.2f}s ({cyc_sim/wall:.1f} cyc/s) insns={insns/1e9:.2f}B "
              f"cycs={cycs/1e9:.2f}B rvfi={len(rvfis)} exact={rvfi_exact}", flush=True)

    obj_cmp = None
    ctl_db = Path("/tmp/clkskip-work/mux-ab/ctl.db")
    cand_db = OUT / "cand.db"
    if ANALYZER.is_file() and ctl_db.is_file():
        p = subprocess.run(
            ["python3", str(ANALYZER), "--elf", str(cand_bin), "--db", str(cand_db),
             "--compare", str(ctl_db), "--out", str(OUT / "compare.json")],
            capture_output=True, text=True,
        )
        if p.returncode == 0 and (OUT / "compare.json").is_file():
            obj_cmp = json.loads((OUT / "compare.json").read_text())

    summary = {
        "rewritten_tus": len(rewritten),
        "ctl_size": ctl_bin.stat().st_size,
        "cand_size": cand_bin.stat().st_size,
        "ctl_sha256": sha256(ctl_bin),
        "cand_sha256": sha256(cand_bin),
        "rvfi_exact": rvfi_exact,
        "runs": runs,
        "objdump_compare": obj_cmp,
        "total_elapsed_s": round(time.time() - t0_all, 1),
    }
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("[sentinel-ab] ALL DONE ->", OUT / "summary.json", flush=True)


if __name__ == "__main__":
    main()
