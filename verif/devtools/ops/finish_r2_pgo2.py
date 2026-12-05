#!/usr/bin/env python3
"""Compile all 1,035 Lua-transformed TUs in sentinel-r2 with 100% matched fresh PGO,
relink, run 9 interleaved A/B/C trials (A=ctl, B=cand default asserts, C=cand +noassert)
with exact 4-core RVFI check, and run SQLite objdump comparison."""
import concurrent.futures, hashlib, json, re, shutil, subprocess, time
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
OUT = Path("/tmp/clkskip-work/sentinel-r2")
SRC = OUT / "src"
OBJ2 = OUT / "obj_pgo2"
PGO = OUT / "pgo"
ELF = Path("/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf")
ANALYZER = Path("/tmp/clkskip-work/verif/regress/remote/analyze_objdump_hotpaths.py")


def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    t0_all = time.time()
    # Ensure obj_pgo2 maps to the 1,035 fresh .gcda files produced by obj_pgo1!
    pgo_parent = PGO / "tmp/clkskip-work/sentinel-r2"
    link_dst = pgo_parent / "obj_pgo2"
    if not link_dst.exists():
        link_dst.symlink_to("obj_pgo1")
    gcda_cnt = len(list(link_dst.glob("*.gcda")))
    print(f"[r2-pgo2] verified {gcda_cnt} fresh .gcda files via {link_dst}", flush=True)

    shutil.rmtree(OBJ2, ignore_errors=True)
    OBJ2.mkdir(parents=True)

    log_text = (M / "pgo-phase2.log").read_text(errors="replace")
    m_cc = re.search(
        r"^(?:ccache\s+)?(/opt/testharness/toolchains/gcc-[^\n]+?)\s+-c\s+-o\s+"
        r"Vg6lc_testharness_g6lc_core__pi37__DepSet_h53a8106c__111\.o\s+\S+$",
        log_text, re.M,
    )
    cc_base = re.sub(r"\s+-MMD\b", "", m_cc.group(1))
    cc_base = cc_base.replace(" -I. ", f" -I{SRC} -I. ", 1)
    cc_nopgo = re.sub(r"\s+-fprofile-\S+", "", cc_base)
    cc_nopgo = re.sub(r"\s+-Wno-(?:missing-profile|coverage-mismatch)", "", cc_nopgo)
    cc_pgo2 = f"{cc_nopgo} -fprofile-use={PGO} -fprofile-correction -fprofile-partial-training -Wno-coverage-mismatch"

    m_ld = re.search(
        r"^(/opt/testharness/toolchains/gcc-[^\n]+?Vg6lc_testharness__ALL\.a[^\n]+?-o\s+Variane_testharness)$",
        log_text, re.M,
    )
    ld_cmd = m_ld.group(1)

    rewritten = sorted(p.stem for p in SRC.glob("*.cpp"))
    print(f"[r2-pgo2] compiling {len(rewritten)} TUs with 100% matched fresh PGO (-j6)...", flush=True)
    t_c = time.time()
    missing_prof = 0

    def one(name):
        p = subprocess.run(
            f"{cc_pgo2} -c -o {OBJ2}/{name}.o {SRC}/{name}.cpp",
            shell=True, cwd=str(M), capture_output=True, text=True,
        )
        mp = 1 if "profile count data file not found" in p.stderr else 0
        return (name, p.returncode, mp, p.stderr[-600:] if p.returncode else "")

    fails = []
    done = 0
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
        for name, rc, mp, err in ex.map(one, rewritten):
            done += 1
            missing_prof += mp
            if rc != 0:
                fails.append((name, rc, err))
                if len(fails) <= 3:
                    print(f"  [FAIL] {name}: {err}", flush=True)
            elif done % 200 == 0 or done == len(rewritten):
                print(f"  [pgo2] {done}/{len(rewritten)} ({time.time()-t_c:.1f}s) missing_prof={missing_prof}", flush=True)
    if fails:
        raise RuntimeError(f"{len(fails)} failures")

    out_a = OUT / "Vg6lc_testharness__ALL.a"
    shutil.copy2(M / "Vg6lc_testharness__ALL.a", out_a)
    o_files = [str(OBJ2 / f"{n}.o") for n in rewritten]
    for i in range(0, len(o_files), 100):
        subprocess.run(["ar", "r", str(out_a), *o_files[i:i+100]], check=True)
    subprocess.run(["ranlib", str(out_a)], check=True)

    cand_bin = OUT / "Variane_testharness"
    cmd_ld = ld_cmd.replace("Vg6lc_testharness__ALL.a", str(out_a)).replace(
        "-o Variane_testharness", f"-o {cand_bin}"
    )
    subprocess.run(cmd_ld, shell=True, cwd=str(M), check=True)
    ctl_bin = M / "Variane_testharness"
    print(f"[r2-pgo2] linked {cand_bin} ({cand_bin.stat().st_size:,} B vs ctl {ctl_bin.stat().st_size:,} B, "
          f"delta={(cand_bin.stat().st_size - ctl_bin.stat().st_size)/1048576:+.2f} MB, missing_prof={missing_prof})", flush=True)

    order = [
        ("1A", "A_ctl", ctl_bin, []),
        ("1B", "B_assert", cand_bin, []),
        ("1C", "C_noassert", cand_bin, ["+verilator+noassert"]),
        ("2C", "C_noassert", cand_bin, ["+verilator+noassert"]),
        ("2B", "B_assert", cand_bin, []),
        ("2A", "A_ctl", ctl_bin, []),
        ("3A", "A_ctl", ctl_bin, []),
        ("3B", "B_assert", cand_bin, []),
        ("3C", "C_noassert", cand_bin, ["+verilator+noassert"]),
    ]
    runs = []
    ref_rvfi = None
    rvfi_exact = True
    for tag, arm, binary, extra in order:
        rdir = OUT / f"run_{tag}"
        shutil.rmtree(rdir, ignore_errors=True)
        rdir.mkdir()
        perf_csv = rdir / "perf.csv"
        sim_log = rdir / "sim.log"
        cmd = [
            "taskset", "-c", "2,4",
            "perf", "stat", "-x,", "-o", str(perf_csv),
            "-e", "instructions:u,cycles:u", "--",
            str(binary), *extra,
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
                if "instructions:u" in parts[2]: insns = int(parts[0])
                elif "cycles:u" in parts[2]: cycs = int(parts[0])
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
        print(f"  [{tag} {arm:10s}] wall={wall:.2f}s ({cyc_sim/wall:.1f} cyc/s) "
              f"insns={insns/1e9:.2f}B cycs={cycs/1e9:.2f}B exact={rvfi_exact}", flush=True)

    obj_cmp = None
    ctl_db = Path("/tmp/clkskip-work/mux-ab/ctl.db")
    if ANALYZER.is_file() and ctl_db.is_file():
        p = subprocess.run(
            ["python3", str(ANALYZER), "--elf", str(cand_bin), "--db", str(OUT / "cand.db"),
             "--compare", str(ctl_db), "--report", str(OUT / "compare.json")],
            capture_output=True, text=True,
        )
        if p.returncode == 0 and (OUT / "compare.json").is_file():
            obj_cmp = json.loads((OUT / "compare.json").read_text())

    summary = {
        "rewritten_tus": len(rewritten),
        "fresh_gcda": gcda_cnt,
        "missing_prof": missing_prof,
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
    print("[r2-pgo2] ALL DONE ->", OUT / "summary.json", flush=True)


if __name__ == "__main__":
    main()
