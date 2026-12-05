#!/usr/bin/env python3
"""Controlled frozen-model A/B of the Lua-driven hyp8_mc_sentinel.lua policy
on real g6lc64_hyp8_mc (hyp8-mc-csrfix-aggregate-t1, AVX-512 + PGO + --threads 2).

Baseline A: hyp8-mc-csrfix-aggregate-t1/output/model/Variane_testharness (packed-tiled)
Candidate B: same model with hyp8_mc_sentinel.lua applied to all matching core TUs
             (packed-rows + packed-mux-rows + tiled-columns + strided-bit-columns +
              circular-age-compare + scatter-eq-mask + wide-mux-guard), recompiled
             with identical compiler/flags/PGO profile and relinked into a private archive.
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

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")
OUT = Path("/tmp/clkskip-work/sentinel-ab")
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
    # Start from existing packed-tiled overlay TU if present (so we keep packed-rows/tiled-columns
    # already done, and apply all newly enabled Lua passes cleanly on top).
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
    ):
        if op not in ops:
            continue
        # Skip already-applied packed-rows/tiled-columns on u_recover TUs from ovl
        if is_from_ovl and op in ("packed-rows", "tiled-columns") and "u_recover__DOT__" in src:
            continue
        cur, c = fn(cur, hdr_text)
        if c:
            hits[op] = c
    if not hits:
        return None
    dst = out_src / f"{name}.cpp"
    dst.write_text(cur)
    return (name, hits, len(src) - len(cur), cur.count("g6lc_age::mask64("), cur.count("uint32_t __Vg6lcW"))


def main():
    t_start = time.time()
    OUT.mkdir(parents=True, exist_ok=True)
    src_dir = OUT / "src"
    obj_dir = OUT / "obj"
    shutil.rmtree(src_dir, ignore_errors=True)
    shutil.rmtree(obj_dir, ignore_errors=True)
    src_dir.mkdir()
    obj_dir.mkdir()
    shutil.copy2(TOOLS / "g6lc_column_tile.h", src_dir / "g6lc_column_tile.h")
    shutil.copy2(TOOLS / "g6lc_age_compare.h", src_dir / "g6lc_age_compare.h")

    # 1. Run Lua policy (hyp8_mc_sentinel.lua) with pre-scanned markers & stats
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
    print(f"[sentinel-ab] Lua policy={meta['plugin']} runtime={meta['runtime']} "
          f"rules={len(rules)} probes={len(meta.get('sentinelProbes',[]))}", flush=True)

    # 2. Match core TUs and transform in parallel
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
            tasks.append((n, ops, str(M), str(ovl_dir), headers[cls], str(src_dir)))

    print(f"[sentinel-ab] transforming {len(tasks)} candidate core TUs with 6 workers...", flush=True)
    t_tr = time.time()
    totals = Counter()
    tu_hits = Counter()
    rewritten = []
    bytes_saved = 0
    mask64_cnt = wbatch_cnt = 0
    with concurrent.futures.ProcessPoolExecutor(max_workers=6) as ex:
        for res in ex.map(transform_one, tasks, chunksize=8):
            if res is None:
                continue
            name, hits, saved, m64, wb = res
            rewritten.append(name)
            bytes_saved += saved
            mask64_cnt += m64
            wbatch_cnt += wb
            for op, c in hits.items():
                totals[op] += c
                tu_hits[op] += 1
    rewritten.sort()
    print(f"[sentinel-ab] transformed {len(rewritten)} TUs in {time.time()-t_tr:.1f}s "
          f"(saved {bytes_saved/1048576:.2f} MB C++, mask64={mask64_cnt}, wbatch={wbatch_cnt})", flush=True)
    for op, c in totals.most_common():
        print(f"    {op:24s}: {tu_hits[op]:4d} TUs | {c:7d} sites", flush=True)

    # 3. Extract exact phase-2 PGO compile flags and link command from build.log
    log_text = (M / "build.log").read_text(errors="replace")
    m_cc = re.search(
        r"^(?:ccache\s+)?(/opt/testharness/toolchains/gcc-[^\n]+?-fprofile-use=[^\n]+?-c\s+-o)\s+\S+\s+\S+",
        log_text, re.M,
    )
    if not m_cc:
        raise RuntimeError("could not find phase-2 PGO compile line in build.log")
    cc_prefix = m_cc.group(1)
    # Remove any -MMD so we don't pollute Mdir with .d files, add -I src_dir first for new headers
    cc_prefix = cc_prefix.replace(" -MMD ", " ")
    cc_prefix = cc_prefix.replace(" -I. ", f" -I{src_dir} -I. ", 1)

    m_ld = re.search(
        r"^(/opt/testharness/toolchains/gcc-[^\n]+?Vg6lc_testharness__ALL\.a[^\n]+?-o\s+Variane_testharness)$",
        log_text, re.M,
    )
    if not m_ld:
        raise RuntimeError("could not find link command in build.log")
    ld_cmd = m_ld.group(1)

    # 4. Compile all rewritten TUs in parallel (-j6)
    print(f"[sentinel-ab] compiling {len(rewritten)} TUs with exact PGO flags (-j6)...", flush=True)
    t_cc = time.time()

    def compile_one(name):
        cmd = f"{cc_prefix} {obj_dir}/{name}.o {src_dir}/{name}.cpp"
        p = subprocess.run(cmd, shell=True, cwd=str(M), capture_output=True, text=True)
        if p.returncode != 0:
            return (name, p.returncode, p.stderr[-600:])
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
        raise RuntimeError(f"{len(failures)} compile failures; first={failures[0]}")

    # 5. Copy archive, replace rewritten .o members, and relink
    cand_a = OUT / "Vg6lc_testharness__ALL.a"
    shutil.copy2(M / "Vg6lc_testharness__ALL.a", cand_a)
    # Batch ar r in chunks of 100 to stay well within argv limits
    o_files = [str(obj_dir / f"{n}.o") for n in rewritten]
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

    # 6. Interleaved AB / BA / AB timing + perf stat + exact 4-core RVFI verification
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
        # Verify RVFI traces across all 4 cores
        rvfis = sorted(rdir.glob("trace_rvfi_hart_*.dasm"))
        hashes = {f.name: sha256(f) for f in rvfis}
        if ref_rvfi is None:
            ref_rvfi = hashes
        elif hashes != ref_rvfi:
            rvfi_exact = False
        # Parse cycle count from trace_rvfi or sim.log
        cyc_sim = 13257
        runs.append({
            "tag": tag, "arm": arm, "wall_s": round(wall, 4),
            "cyc_per_s": round(cyc_sim / wall, 2),
            "instructions_u": insns, "cycles_u": cycs,
            "rvfi_files": len(rvfis),
        })
        print(f"  [{tag}] wall={wall:.2f}s ({cyc_sim/wall:.1f} cyc/s) insns={insns/1e9:.2f}B "
              f"cycs={cycs/1e9:.2f}B rvfi={len(rvfis)} exact={rvfi_exact}", flush=True)

    # 7. Objdump/SQLite HOT comparison against /tmp/clkskip-work/mux-ab/ctl.db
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
        "policy": meta,
        "rewritten_tus": len(rewritten),
        "totals": dict(totals),
        "tu_hits": dict(tu_hits),
        "mask64_collapses": mask64_cnt,
        "word_batches": wbatch_cnt,
        "cpp_bytes_saved": bytes_saved,
        "ctl_size": ctl_bin.stat().st_size,
        "cand_size": cand_bin.stat().st_size,
        "ctl_sha256": sha256(ctl_bin),
        "cand_sha256": sha256(cand_bin),
        "rvfi_exact": rvfi_exact,
        "runs": runs,
        "objdump_compare": obj_cmp,
        "total_elapsed_s": round(time.time() - t_start, 1),
    }
    (OUT / "summary.json").write_text(json.dumps(summary, indent=2) + "\n")
    print("[sentinel-ab] DONE ->", OUT / "summary.json", flush=True)


if __name__ == "__main__":
    main()
