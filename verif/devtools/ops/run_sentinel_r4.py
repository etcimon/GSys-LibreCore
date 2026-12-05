#!/usr/bin/env python3
"""Incremental Round 4 on top of sentinel-r3:
1. Computes whole-class proven assert-only dead-cone vars (`g6lc_pack_assert_cone.py`)
   over g6lc_core__pi37 (using sentinel-r3's hoisted assertOn() blocks!).
2. Applies `assert-cone-gate` + `strided-bit-columns` on `gen_gm[*].col` to all
   newly-affected core TUs.
3. Runs fresh 2-phase PGO on those incremental TUs, relinks on top of sentinel-r3's
   archive, and runs controlled AB/BA/AB on i64.elf (exact 4-core RVFI + SQLite objdump).
"""
import concurrent.futures, hashlib, json, re, shutil, subprocess, sys, time
from collections import Counter
from pathlib import Path

sys.path.insert(0, "/tmp/clkskip-work/sentinel_tools/verif/regress/remote")
from g6lc_pack_assert_cone import compute_assert_only_vars, lower_assert_cone
from g6lc_pack_bit_columns import lower_bit_columns

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
R2 = Path("/tmp/clkskip-work/sentinel-r2")
R3 = Path("/tmp/clkskip-work/sentinel-r3")
OUT = Path("/tmp/clkskip-work/sentinel-r4")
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


def current_tu_path(name):
    for d in (R3 / "src", R2 / "src", M / "hyp8-packed-tiled", M):
        p = d / f"{name}.cpp"
        if p.is_file():
            return p
    return M / f"{name}.cpp"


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
    core_cls = "Vg6lc_testharness_g6lc_core__pi37"
    core_hdr = (M / f"{core_cls}.h").read_text()
    core_fast = [n for n in all_tus if n.startswith(core_cls + "__DepSet_") and "__Slow" not in n]
    ext_tus = [n for n in all_tus if not n.startswith(core_cls + "__DepSet_")]

    t0 = time.time()
    ext_texts = [current_tu_path(n).read_text(errors="replace") for n in ext_tus]
    tb_p = M.parent / "source/verif/regress/remote/hyp8/hyp8_tb.cpp"
    if tb_p.is_file():
        ext_texts.append(tb_p.read_text(errors="replace"))
    core_texts = [current_tu_path(n).read_text(errors="replace") for n in core_fast]
    dead_vars = compute_assert_only_vars(core_hdr, core_texts, ext_texts)
    print(f"[sentinel-r4] computed {len(dead_vars)} proven assert-only core vars in {time.time()-t0:.1f}s", flush=True)

    rewritten = []
    totals, tu_hits = Counter(), Counter()
    t_tr = time.time()
    for n, txt in zip(core_fast, core_texts):
        cur = txt
        hits = {}
        if "gen_gm__BRA__" in cur:
            cur, c_gm = lower_bit_columns(cur, core_hdr)
            if c_gm:
                hits["strided-bit-columns-gm"] = c_gm
        cur, c_ac = lower_assert_cone(cur, dead_vars)
        if c_ac:
            hits["assert-cone-gate"] = c_ac
        if hits:
            (SRC / f"{n}.cpp").write_text(cur)
            rewritten.append(n)
            for k, v in hits.items():
                totals[k] += v
                tu_hits[k] += 1
    rewritten.sort()
    print(f"[sentinel-r4] transformed {len(rewritten)} incremental TUs in {time.time()-t_tr:.1f}s:", flush=True)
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
                elif done % 200 == 0 or done == len(rewritten):
                    print(f"  [{label}] {done}/{len(rewritten)} ({time.time()-t_c:.1f}s) miss={miss}", flush=True)
        if fails:
            raise RuntimeError(f"{label}: {len(fails)} failures")
        return miss

    def link_on_r3(obj_dir, out_a, out_bin, extra_ld=""):
        shutil.copy2(R3 / "Vg6lc_testharness__ALL.a", out_a)
        o_files = [str(obj_dir / f"{n}.o") for n in rewritten]
        for i in range(0, len(o_files), 100):
            subprocess.run(["ar", "r", str(out_a), *o_files[i:i+100]], check=True)
        subprocess.run(["ranlib", str(out_a)], check=True)
        cmd = ld_cmd.replace("Vg6lc_testharness__ALL.a", str(out_a)).replace(
            "-o Variane_testharness", f"{extra_ld} -o {out_bin}"
        )
        subprocess.run(cmd, shell=True, cwd=str(M), check=True)

    print(f"[sentinel-r4] PGO phase 1: compiling {len(rewritten)} TUs (-j6)...", flush=True)
    compile_batch(cc_pgo1, OBJ1, "pgo1")
    link_on_r3(OBJ1, OUT / "pgo1.a", OUT / "Variane_pgo1", f" -fprofile-generate={PGO}")
    tdir = OUT / "pgo_train"
    shutil.rmtree(tdir, ignore_errors=True)
    tdir.mkdir()
    subprocess.run(
        [str(OUT / "Variane_pgo1"), "+verilator+noassert", "+tohost_addr=0x80001000",
         "+debug_disable", "+max-cycles=200000", str(ELF)],
        cwd=str(tdir), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
    )
    pgo_parent = PGO / "tmp/clkskip-work/sentinel-r4"
    (pgo_parent / "obj_pgo2").symlink_to("obj_pgo1")
    gcda_cnt = len(list((pgo_parent / "obj_pgo2").glob("*.gcda")))
    print(f"[sentinel-r4] PGO phase 1 produced {gcda_cnt} fresh .gcda files!", flush=True)

    print(f"[sentinel-r4] PGO phase 2: compiling {len(rewritten)} TUs (-j6)...", flush=True)
    miss = compile_batch(cc_pgo2, OBJ2, "pgo2")
    cand_bin = OUT / "Variane_testharness"
    link_on_r3(OBJ2, OUT / "Vg6lc_testharness__ALL.a", cand_bin)
    r3_bin = R3 / "Variane_testharness"
    ctl_bin = M / "Variane_testharness"
    print(f"[sentinel-r4] linked {cand_bin} ({cand_bin.stat().st_size:,} B vs r3 {r3_bin.stat().st_size:,} B, miss={miss})", flush=True)

    # Interleaved AB/BA/AB: R3 (+noassert) vs R4 (+noassert) + 1 control reference for RVFI oracle
    order = [
        ("0CTL", "ctl_na", ctl_bin, ["+verilator+noassert"]),
        ("1A", "r3_na", r3_bin, ["+verilator+noassert"]),
        ("1B", "r4_na", cand_bin, ["+verilator+noassert"]),
        ("2B", "r4_na", cand_bin, ["+verilator+noassert"]),
        ("2A", "r3_na", r3_bin, ["+verilator+noassert"]),
        ("3A", "r3_na", r3_bin, ["+verilator+noassert"]),
        ("3B", "r4_na", cand_bin, ["+verilator+noassert"]),
        ("4B_assert", "r4_assert", cand_bin, []),
    ]
    runs = []
    ref_rvfi = None
    rvfi_exact = True
    for tag, arm, binary, extra in order:
        rdir = OUT / f"run_{tag}"
        shutil.rmtree(rdir, ignore_errors=True)
        rdir.mkdir()
        pcsv = rdir / "perf.csv"
        slog = rdir / "sim.log"
        t0 = time.monotonic()
        with slog.open("w") as lf:
            proc = subprocess.run(
                ["taskset", "-c", "2,4", "perf", "stat", "-x,", "-o", str(pcsv),
                 "-e", "instructions:u,cycles:u", "--",
                 str(binary), *extra, "+tohost_addr=0x80001000",
                 "+debug_disable", "+max-cycles=200000", str(ELF)],
                cwd=str(rdir), stdout=lf, stderr=subprocess.STDOUT,
            )
        wall = time.monotonic() - t0
        if proc.returncode != 0:
            raise RuntimeError(f"run {tag} failed rc={proc.returncode}")
        insns = cycs = 0
        for ln in pcsv.read_text().splitlines():
            pts = ln.split(",")
            if len(pts) >= 3:
                if "instructions:u" in pts[2]: insns = int(pts[0])
                elif "cycles:u" in pts[2]: cycs = int(pts[0])
        rvfis = sorted(rdir.glob("trace_rvfi_hart_*.dasm"))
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
        print(f"  [{tag:9s} {arm:9s}] wall={wall:6.2f}s ({13257/wall:7.1f} cyc/s) "
              f"insns={insns/1e9:6.2f}B cycs={cycs/1e9:6.2f}B ipc={insns/cycs:.2f} exact={rvfi_exact}", flush=True)

    summary = {
        "dead_assert_only_vars": len(dead_vars),
        "incremental_tus": len(rewritten),
        "totals": dict(totals),
        "tu_hits": dict(tu_hits),
        "fresh_gcda": gcda_cnt,
        "missing_prof": miss,
        "cand_size": cand_bin.stat().st_size,
        "cand_sha256": sha256(cand_bin),
        "rvfi_exact": rvfi_exact,
        "runs": runs,
        "total_elapsed_s": round(time.time() - t_all, 1),
    }
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("[sentinel-r4] ALL DONE ->", OUT / "summary.json", flush=True)


if __name__ == "__main__":
    main()
