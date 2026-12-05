#!/usr/bin/env python3
"""Incremental Round 3 on top of sentinel-r2:
1. Re-transforms ONLY TUs affected by gather_bits64_x4 (mem_col) + generalized
   assert-guard-hoist (all pure assertOn() guards across core + root/cluster).
2. Runs fresh 2-phase PGO on those newly-updated TUs, replaces them into a copy
   of sentinel-r2/Vg6lc_testharness__ALL.a, relinks, and runs 9 interleaved
   A/B/C trials (A=ctl, B=r3 default asserts, C=r3 +verilator+noassert) on i64.elf
   with 100% 4-core RVFI exactness + SQLite objdump comparison.
"""
import concurrent.futures, hashlib, json, os, re, shutil, subprocess, sys, time
from collections import Counter
from pathlib import Path

sys.path.insert(0, "/tmp/clkskip-work/sentinel_tools/verif/regress/remote")
from g6lc_pack_bit_columns import lower_bit_columns
from g6lc_pack_assert_guard import lower_assert_guard

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
R2 = Path("/tmp/clkskip-work/sentinel-r2")
OUT = Path("/tmp/clkskip-work/sentinel-r3")
SRC = OUT / "src"
OBJ1 = OUT / "obj_pgo1"
OBJ2 = OUT / "obj_pgo2"
PGO = OUT / "pgo"
ELF = Path("/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf")
TOOLS = Path("/tmp/clkskip-work/sentinel_tools/verif/regress/remote")
ANALYZER = Path("/tmp/clkskip-work/verif/regress/remote/analyze_objdump_hotpaths.py")


def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def transform_one(args):
    name, m_str, ovl_str, r2_src_str, hdr_text, out_src_str = args
    m_dir, ovl_dir, r2_src, out_src = Path(m_str), Path(ovl_str), Path(r2_src_str), Path(out_src_str)
    # For mem_col TUs, start from original Mdir (since R2 already rewrote them with x1 gather_bits64);
    # for all other TUs, start from R2 if present, else ovl, else Mdir.
    orig_p = m_dir / f"{name}.cpp"
    orig_txt = orig_p.read_text()
    hits = {}
    if "i_sb_commit_bundle__DOT__mem_col" in orig_txt:
        cur = orig_txt
        cur, c_bc = lower_bit_columns(cur, hdr_text)
        if c_bc:
            hits["strided-bit-columns-x4"] = c_bc
        if "->assertOn()" in cur:
            cur, c_ag = lower_assert_guard(cur, hdr_text)
            if c_ag:
                hits["assert-guard-hoist"] = c_ag
    else:
        r2_p = r2_src / f"{name}.cpp"
        ovl_p = ovl_dir / f"{name}.cpp"
        base_txt = r2_p.read_text() if r2_p.is_file() else (ovl_p.read_text() if ovl_p.is_file() else orig_txt)
        if "->assertOn()" not in base_txt:
            return None
        cur, c_ag = lower_assert_guard(base_txt, hdr_text)
        if not c_ag:
            return None
        hits["assert-guard-hoist"] = c_ag
    if not hits:
        return None
    (out_src / f"{name}.cpp").write_text(cur)
    return (name, hits, cur.count("gather_bits64_x4"))


def main():
    t_all = time.time()
    for d in (SRC, OBJ1, OBJ2, PGO):
        shutil.rmtree(d, ignore_errors=True)
        d.mkdir(parents=True, exist_ok=True)
    shutil.copy2(TOOLS / "g6lc_column_tile.h", SRC / "g6lc_column_tile.h")
    shutil.copy2(TOOLS / "g6lc_age_compare.h", SRC / "g6lc_age_compare.h")

    classes = (M / "Vg6lc_testharness_classes.mk").read_text()
    all_tus = sorted(set(re.findall(
        r"^[ \t]*(Vg6lc_testharness\w*__DepSet_\w+)[ \t]*\\?[ \t]*$", classes, re.M | re.ASCII
    )))
    # Include all core TUs (and any other DepSet TUs with assertOn())
    headers = {}
    tasks = []
    ovl_dir = M / "hyp8-packed-tiled"
    r2_src = R2 / "src"
    for n in all_tus:
        cls = n.split("__DepSet_")[0]
        if cls not in headers:
            hp = M / f"{cls}.h"
            headers[cls] = hp.read_text() if hp.is_file() else ""
        tasks.append((n, str(M), str(ovl_dir), str(r2_src), headers[cls], str(SRC)))

    t_tr = time.time()
    totals, tu_hits = Counter(), Counter()
    rewritten = []
    x4_cnt = 0
    with concurrent.futures.ProcessPoolExecutor(max_workers=6) as ex:
        for res in ex.map(transform_one, tasks, chunksize=16):
            if res is None:
                continue
            name, hits, x4 = res
            rewritten.append(name)
            x4_cnt += x4
            for op, c in hits.items():
                totals[op] += c
                tu_hits[op] += 1
    rewritten.sort()
    print(f"[sentinel-r3] transformed {len(rewritten)} incremental TUs in {time.time()-t_tr:.1f}s "
          f"(gather_bits64_x4={x4_cnt})", flush=True)
    for op, c in totals.most_common():
        print(f"    {op:26s}: {tu_hits[op]:4d} TUs | {c:7d} sites", flush=True)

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
    cc_pgo1 = f"{cc_nopgo} -fprofile-generate={PGO} -fprofile-update=atomic"
    cc_pgo2 = f"{cc_nopgo} -fprofile-use={PGO} -fprofile-correction -fprofile-partial-training -Wno-coverage-mismatch"

    m_ld = re.search(
        r"^(/opt/testharness/toolchains/gcc-[^\n]+?Vg6lc_testharness__ALL\.a[^\n]+?-o\s+Variane_testharness)$",
        log_text, re.M,
    )
    ld_cmd = m_ld.group(1)

    def compile_batch(cc_cmd, obj_dir, label):
        t_c = time.time()
        def one(name):
            p = subprocess.run(
                f"{cc_cmd} -c -o {obj_dir}/{name}.o {SRC}/{name}.cpp",
                shell=True, cwd=str(M), capture_output=True, text=True,
            )
            mp = 1 if "profile count data file not found" in p.stderr else 0
            return (name, p.returncode, mp, p.stderr[-600:] if p.returncode else "")
        fails, done, miss = [], 0, 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
            for name, rc, mp, err in ex.map(one, rewritten):
                done += 1
                miss += mp
                if rc != 0:
                    fails.append((name, rc, err))
                    if len(fails) <= 3:
                        print(f"  [FAIL {label}] {name}: {err}", flush=True)
                elif done % 100 == 0 or done == len(rewritten):
                    print(f"  [{label}] {done}/{len(rewritten)} ({time.time()-t_c:.1f}s) miss={miss}", flush=True)
        if fails:
            raise RuntimeError(f"{label}: {len(fails)} failures")
        return miss

    def link_on_r2(obj_dir, out_a, out_bin, extra_ld=""):
        shutil.copy2(R2 / "Vg6lc_testharness__ALL.a", out_a)
        o_files = [str(obj_dir / f"{n}.o") for n in rewritten]
        for i in range(0, len(o_files), 100):
            subprocess.run(["ar", "r", str(out_a), *o_files[i:i+100]], check=True)
        subprocess.run(["ranlib", str(out_a)], check=True)
        cmd = ld_cmd.replace("Vg6lc_testharness__ALL.a", str(out_a)).replace(
            "-o Variane_testharness", f"{extra_ld} -o {out_bin}"
        )
        subprocess.run(cmd, shell=True, cwd=str(M), check=True)

    print(f"[sentinel-r3] PGO phase 1: compiling {len(rewritten)} TUs (-j6)...", flush=True)
    compile_batch(cc_pgo1, OBJ1, "pgo1")
    link_on_r2(OBJ1, OUT / "pgo1.a", OUT / "Variane_pgo1", f" -fprofile-generate={PGO}")
    tdir = OUT / "pgo_train"
    shutil.rmtree(tdir, ignore_errors=True)
    tdir.mkdir()
    subprocess.run(
        [str(OUT / "Variane_pgo1"), "+verilator+noassert", "+tohost_addr=0x80001000",
         "+debug_disable", "+max-cycles=200000", str(ELF)],
        cwd=str(tdir), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
    )
    # Symlink obj_pgo2 -> obj_pgo1 inside PGO mirror dir so 100% of .gcda match!
    pgo_parent = PGO / "tmp/clkskip-work/sentinel-r3"
    (pgo_parent / "obj_pgo2").symlink_to("obj_pgo1")
    gcda_cnt = len(list((pgo_parent / "obj_pgo2").glob("*.gcda")))
    print(f"[sentinel-r3] PGO phase 1 produced {gcda_cnt} fresh .gcda files!", flush=True)

    print(f"[sentinel-r3] PGO phase 2: compiling {len(rewritten)} TUs (-j6)...", flush=True)
    miss = compile_batch(cc_pgo2, OBJ2, "pgo2")
    cand_bin = OUT / "Variane_testharness"
    link_on_r2(OBJ2, OUT / "Vg6lc_testharness__ALL.a", cand_bin)
    ctl_bin = M / "Variane_testharness"
    print(f"[sentinel-r3] linked {cand_bin} ({cand_bin.stat().st_size:,} B vs ctl {ctl_bin.stat().st_size:,} B, "
          f"delta={(cand_bin.stat().st_size - ctl_bin.stat().st_size)/1048576:+.2f} MB, miss={miss})", flush=True)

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
        "incremental_tus": len(rewritten),
        "totals": dict(totals),
        "tu_hits": dict(tu_hits),
        "gather_bits64_x4": x4_cnt,
        "fresh_gcda": gcda_cnt,
        "missing_prof": miss,
        "ctl_size": ctl_bin.stat().st_size,
        "cand_size": cand_bin.stat().st_size,
        "ctl_sha256": sha256(ctl_bin),
        "cand_sha256": sha256(cand_bin),
        "rvfi_exact": rvfi_exact,
        "runs": runs,
        "objdump_compare": obj_cmp,
        "total_elapsed_s": round(time.time() - t_all, 1),
    }
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("[sentinel-r3] ALL DONE ->", OUT / "summary.json", flush=True)


if __name__ == "__main__":
    main()
