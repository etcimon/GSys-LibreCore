#!/usr/bin/env python3
"""Round 2 Lua Sentinel/DFG + Fresh PGO A/B on real g6lc64_hyp8_mc.

Applies the full hyp8_mc_sentinel.lua policy (including AVX-512 older32_const_a,
cached column64, and assert-guard-hoist), runs a 2-phase fresh PGO pass over
the rewritten TUs (preserving untouched TUs' PGO profiles), relinks, and runs
controlled AB/BA/AB on i64.elf (default assertOn + +verilator+noassert) with
exact 4-core RVFI verification.
"""
import concurrent.futures
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
from collections import Counter
from pathlib import Path

sys.path.insert(0, "/tmp/clkskip-work/sentinel_tools/verif/regress/remote")
from g6lc_tuning_policy import select_policy, class_rules
from g6lc_hyp8_tuning import _scan_tu_markers, _parse_vlt_stats
from g6lc_pack_generated_rows import lower, lower_mux_rows
from g6lc_pack_columns import lower_columns
from g6lc_pack_bit_columns import lower_bit_columns
from g6lc_pack_age_compare import lower_age_compare
from g6lc_pack_scatter_mask import lower_scatter_mask
from g6lc_pack_wide_mux import lower_wide_mux
from g6lc_pack_assert_guard import lower_assert_guard

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
OUT = Path("/tmp/clkskip-work/sentinel-r2")
SRC = OUT / "src"
OBJ1 = OUT / "obj_pgo1"
OBJ2 = OUT / "obj_pgo2"
PGO = OUT / "pgo"
ELF = Path("/tmp/hyp8-lane-ab.U2p5fd/long64.XCRy9X/i64.elf")
TOOLS = Path("/tmp/clkskip-work/sentinel_tools/verif/regress/remote")
PLUGIN = TOOLS / "hyp8/policies/hyp8_mc_sentinel.lua"
ANALYZER = Path("/tmp/clkskip-work/verif/regress/remote/analyze_objdump_hotpaths.py")

os.environ["PATH"] = "/opt/testharness/toolchains/lua-5.4.7/bin:" + os.environ.get("PATH", "")


def sha256(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def transform_one(args):
    name, ops, m_str, ovl_str, hdr_text, out_src_str = args
    m_dir, ovl_dir, out_src = Path(m_str), Path(ovl_str), Path(out_src_str)
    base_p = ovl_dir / f"{name}.cpp"
    is_from_ovl = base_p.is_file()
    src = base_p.read_text() if is_from_ovl else (m_dir / f"{name}.cpp").read_text()
    cur = src
    hits = {}
    for op, fn in (
        ("packed-rows", lower),
        ("packed-mux-rows", lower_mux_rows),
        ("tiled-columns", lower_columns),
        ("strided-bit-columns", lower_bit_columns),
        ("circular-age-compare", lower_age_compare),
        ("scatter-eq-mask", lower_scatter_mask),
        ("wide-mux-guard", lower_wide_mux),
        ("assert-guard-hoist", lower_assert_guard),
    ):
        if op not in ops:
            continue
        if is_from_ovl and op in ("packed-rows", "tiled-columns") and "u_recover__DOT__" in src:
            continue
        cur, c = fn(cur, hdr_text)
        if c:
            hits[op] = c
    if not hits:
        return None
    (out_src / f"{name}.cpp").write_text(cur)
    return (name, hits, len(src) - len(cur), cur.count("older32_const_a"), cur.count("older32_u8"))


def main():
    t_all = time.time()
    for d in (SRC, OBJ1, OBJ2, PGO):
        shutil.rmtree(d, ignore_errors=True)
        d.mkdir(parents=True, exist_ok=True)
    shutil.copy2(TOOLS / "g6lc_column_tile.h", SRC / "g6lc_column_tile.h")
    shutil.copy2(TOOLS / "g6lc_age_compare.h", SRC / "g6lc_age_compare.h")

    # 1. Run Lua policy
    classes = (M / "Vg6lc_testharness_classes.mk").read_text()
    all_tus = sorted(set(re.findall(
        r"^[ \t]*(Vg6lc_testharness\w*__DepSet_\w+)[ \t]*\\?[ \t]*$", classes, re.M | re.ASCII
    )))
    verf = (M / "Vg6lc_testharness__verFiles.dat").read_text()
    vlt_cmd = re.findall(r'^C "(.*)"$', verf, re.M)[0]
    markers = _scan_tu_markers(M, all_tus)
    vlt_stats = _parse_vlt_stats(M / "Vg6lc_testharness__stats.txt")
    rules, meta = select_policy(
        "Vg6lc_testharness", vlt_cmd, PLUGIN, markers=markers, stats=vlt_stats
    )
    print(f"[sentinel-r2] Lua policy={meta['plugin']} rules={len(rules)} markers={len(markers)}", flush=True)

    # 2. Transform TUs in parallel
    ovl_dir = M / "hyp8-packed-tiled"
    core_tus = [n for n in all_tus if class_rules(rules, n.split("__DepSet_")[0])]
    headers = {h: (M / f"{h}.h").read_text() for h in {n.split("__DepSet_")[0] for n in core_tus}}
    tasks = []
    for n in core_tus:
        cls = n.split("__DepSet_")[0]
        p = ovl_dir / f"{n}.cpp"
        txt = p.read_text() if p.is_file() else (M / f"{n}.cpp").read_text()
        ops = sorted({op for mk, op in class_rules(rules, cls) if mk in txt})
        if ops:
            tasks.append((n, ops, str(M), str(ovl_dir), headers[cls], str(SRC)))

    t_tr = time.time()
    totals, tu_hits = Counter(), Counter()
    rewritten = []
    bytes_saved = vec_ca = vec_u8 = 0
    with concurrent.futures.ProcessPoolExecutor(max_workers=6) as ex:
        for res in ex.map(transform_one, tasks, chunksize=8):
            if res is None:
                continue
            name, hits, saved, ca, u8 = res
            rewritten.append(name)
            bytes_saved += saved
            vec_ca += ca
            vec_u8 += u8
            for op, c in hits.items():
                totals[op] += c
                tu_hits[op] += 1
    rewritten.sort()
    print(f"[sentinel-r2] transformed {len(rewritten)} TUs in {time.time()-t_tr:.1f}s "
          f"(saved {bytes_saved/1048576:.2f} MB C++, older32_const_a={vec_ca}, older32_u8={vec_u8})", flush=True)
    for op, c in totals.most_common():
        print(f"    {op:24s}: {tu_hits[op]:4d} TUs | {c:7d} sites", flush=True)

    # 3. Extract compile/link commands from pgo-phase2.log
    log_text = (M / "pgo-phase2.log").read_text(errors="replace")
    m_cc = re.search(
        r"^(?:ccache\s+)?(/opt/testharness/toolchains/gcc-[^\n]+?)\s+-c\s+-o\s+"
        r"Vg6lc_testharness_g6lc_core__pi37__DepSet_h53a8106c__111\.o\s+\S+$",
        log_text, re.M,
    )
    assert m_cc, "no compile template"
    cc_base = re.sub(r"\s+-MMD\b", "", m_cc.group(1))
    cc_base = cc_base.replace(" -I. ", f" -I{SRC} -I. ", 1)
    # Strip old -fprofile-use=... flags to form phase1 (-fprofile-generate) and phase2 (-fprofile-use=PGO)
    cc_nopgo = re.sub(r"\s+-fprofile-\S+", "", cc_base)
    cc_nopgo = re.sub(r"\s+-Wno-(?:missing-profile|coverage-mismatch)", "", cc_nopgo)
    cc_pgo1 = f"{cc_nopgo} -fprofile-generate={PGO} -fprofile-update=atomic"
    cc_pgo2 = f"{cc_nopgo} -fprofile-use={PGO} -fprofile-correction -fprofile-partial-training -Wno-missing-profile -Wno-coverage-mismatch"

    m_ld = re.search(
        r"^(/opt/testharness/toolchains/gcc-[^\n]+?Vg6lc_testharness__ALL\.a[^\n]+?-o\s+Variane_testharness)$",
        log_text, re.M,
    )
    assert m_ld, "no link command"
    ld_cmd = m_ld.group(1)

    def compile_batch(cc_cmd, obj_dir, label):
        t_c = time.time()
        def one(name):
            p = subprocess.run(
                f"{cc_cmd} -c -o {obj_dir}/{name}.o {SRC}/{name}.cpp",
                shell=True, cwd=str(M), capture_output=True, text=True,
            )
            return (name, p.returncode, p.stderr[-600:] if p.returncode else "")
        fails = []
        done = 0
        with concurrent.futures.ThreadPoolExecutor(max_workers=6) as ex:
            for name, rc, err in ex.map(one, rewritten):
                done += 1
                if rc != 0:
                    fails.append((name, rc, err))
                    if len(fails) <= 3:
                        print(f"  [FAIL {label}] {name}: {err}", flush=True)
                elif done % 200 == 0 or done == len(rewritten):
                    print(f"  [{label}] {done}/{len(rewritten)} ({time.time()-t_c:.1f}s)", flush=True)
        if fails:
            raise RuntimeError(f"{label}: {len(fails)} failures")

    def link_archive(obj_dir, out_a, out_bin, extra_ld=""):
        shutil.copy2(M / "Vg6lc_testharness__ALL.a", out_a)
        o_files = [str(obj_dir / f"{n}.o") for n in rewritten]
        for i in range(0, len(o_files), 100):
            subprocess.run(["ar", "r", str(out_a), *o_files[i:i+100]], check=True)
        subprocess.run(["ranlib", str(out_a)], check=True)
        cmd = ld_cmd.replace("Vg6lc_testharness__ALL.a", str(out_a)).replace(
            "-o Variane_testharness", f"{extra_ld} -o {out_bin}"
        )
        subprocess.run(cmd, shell=True, cwd=str(M), check=True)

    # 4. PGO Phase 1: instrument rewritten TUs, train on i64.elf (with +verilator+noassert so cold assert branches stay cold!)
    print(f"[sentinel-r2] PGO phase 1: compiling {len(rewritten)} instrumented TUs (-j6)...", flush=True)
    compile_batch(cc_pgo1, OBJ1, "pgo1")
    link_archive(OBJ1, OUT / "pgo1.a", OUT / "Variane_pgo1", f" -fprofile-generate={PGO}")
    tdir = OUT / "pgo_train"
    shutil.rmtree(tdir, ignore_errors=True)
    tdir.mkdir()
    print("[sentinel-r2] PGO training run on i64.elf...", flush=True)
    subprocess.run(
        [str(OUT / "Variane_pgo1"), "+verilator+noassert", "+tohost_addr=0x80001000",
         "+debug_disable", "+max-cycles=200000", str(ELF)],
        cwd=str(tdir), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=True,
    )
    gcda_cnt = len(list(PGO.glob("*.gcda")))
    print(f"[sentinel-r2] PGO phase 1 produced {gcda_cnt} fresh .gcda files!", flush=True)

    # 5. PGO Phase 2: recompile rewritten TUs with fresh PGO and relink
    print(f"[sentinel-r2] PGO phase 2: compiling {len(rewritten)} optimized TUs (-j6)...", flush=True)
    compile_batch(cc_pgo2, OBJ2, "pgo2")
    cand_bin = OUT / "Variane_testharness"
    link_archive(OBJ2, OUT / "Vg6lc_testharness__ALL.a", cand_bin)
    ctl_bin = M / "Variane_testharness"
    print(f"[sentinel-r2] linked {cand_bin} ({cand_bin.stat().st_size:,} B vs ctl {ctl_bin.stat().st_size:,} B, "
          f"delta={(cand_bin.stat().st_size - ctl_bin.stat().st_size)/1048576:+.2f} MB)", flush=True)

    # 6. Controlled interleaved A/B (A=ctl, B=cand default asserts, C=cand +verilator+noassert)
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

    # 7. Objdump/SQLite HOT comparison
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
        "policy": meta,
        "rewritten_tus": len(rewritten),
        "totals": dict(totals),
        "tu_hits": dict(tu_hits),
        "older32_const_a": vec_ca,
        "older32_u8": vec_u8,
        "fresh_gcda": gcda_cnt,
        "ctl_size": ctl_bin.stat().st_size,
        "cand_size": cand_bin.stat().st_size,
        "rvfi_exact": rvfi_exact,
        "runs": runs,
        "objdump_compare": obj_cmp,
        "total_elapsed_s": round(time.time() - t_all, 1),
    }
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("[sentinel-r2] ALL DONE ->", OUT / "summary.json", flush=True)


if __name__ == "__main__":
    main()
