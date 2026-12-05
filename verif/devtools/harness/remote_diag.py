#!/usr/bin/env python3
"""Deep diagnostic on baseline remote tb_g6lc_apu_vgtop build."""
import sys, re, glob, json, subprocess
from collections import defaultdict, Counter
from pathlib import Path

OUT = Path("/opt/testharness/runs/apu-opt-ab/builds/base")
SRC = Path("/opt/testharness/runs/apu-opt-ab/source")
VLT = Path("/opt/testharness/toolchains/verilator-v5.008-g6lc-clkskip")

def group_perf(datafile, label):
    p = subprocess.run(["perf", "report", "-i", str(datafile), "--stdio", "--no-children", "--percent-limit", "0.05"],
                       capture_output=True, text=True)
    groups = defaultdict(float)
    top_root = []
    total = 0.0
    for ln in p.stdout.splitlines():
        m = re.match(r"\s*([\d.]+)%\s+\S+\s+\S+\s+\[.\]\s+(.*)", ln)
        if not m:
            continue
        pct, sym = float(m.group(1)), m.group(2)
        total += pct
        if "fpnew_divsqrt" in sym: g = "fpnew_divsqrt (8 lanes)"
        elif "fpnew_cast_multi" in sym: g = "fpnew_cast_multi (8 lanes)"
        elif "fpnew_fma" in sym: g = "fpnew_fma (lanes+rast)"
        elif "fpnew_noncomp" in sym: g = "fpnew_noncomp (8 lanes)"
        elif "vndec" in sym: g = "g6lc_apu_vndec"
        elif "tc_sram" in sym: g = "tc_sram"
        elif "_eval_triggers" in sym: g = "_eval_triggers__act"
        elif "_eval_act" in sym: g = "_eval_act"
        elif "_eval_nba" in sym: g = "_eval_nba"
        elif "_eval(" in sym: g = "_eval"
        elif "_nba_sequent__TOP__" in sym:
            g = "root::_nba_sequent__TOP__*"
            top_root.append((pct, sym.split("(")[0].split("___")[-1]))
        elif "_act_" in sym: g = "root::_act_*"
        else: g = "other: " + sym[:45]
        groups[g] += pct
    print(f"=== Perf grouped: {label} (accounted {total:.1f}%) ===")
    for g, v in sorted(groups.items(), key=lambda kv: -kv[1])[:20]:
        print(f"  {v:6.2f}%  {g}")
    print("  Top root NBA funcs:", ", ".join(f"{n}={pct:.2f}%" for pct, n in top_root[:12]))

group_perf(OUT / "perf_xfer.data", "ue_cpos_xfer_big_1")
group_perf(OUT / "perf_mrt8.data", "ue_gpos_mrt8_1")

print("\n=== Inspect _eval_triggers__act, _eval_act, _eval_nba ===")
sim = OUT / "sim"
for f in sorted(sim.glob("*__DepSet_*.cpp")):
    if "__Slow" in f.name:
        continue
    t = f.read_text(errors="replace")
    for fn in ("___eval_triggers__act(", "___eval_act(", "___eval_nba(", "___eval("):
        idx = t.find(fn)
        if idx != -1:
            end = t.find("\n}\n", idx)
            body = t[idx:end+3]
            lines = body.splitlines()
            print(f"--- {fn} in {f.name} ({len(lines)} lines) ---")
            for l in lines[:40]:
                print("  " + l[:140])
            if len(lines) > 40:
                print(f"  ... ({len(lines)-40} more lines)")

print("\n=== Exact UNOPTFLAT warnings (re-verilating to /tmp/unopt_check without UNOPTFLAT waivers) ===")
# Make a stripped copy of apu_exec.vlt without UNOPTFLAT waivers
vlt_txt = (SRC / "verif/tb/apu/apu_exec.vlt").read_text()
stripped = "\n".join(ln for ln in vlt_txt.splitlines() if "UNOPTFLAT" not in ln) + "\n"
tmp_vlt = Path("/tmp/apu_exec_unopt.vlt")
tmp_vlt.write_text(stripped)
env = dict(**subprocess.os.environ, VERILATOR_ROOT=str(VLT / "runtime"), CVA6_REPO_DIR=str(SRC))
p = subprocess.run([
    str(VLT / "bin/verilator_bin"), "--cc", "--timing", "--assert", "-Wall", "-Wno-fatal",
    "--unroll-count", "256", "--unroll-stmts", "131072",
    "-Wno-TIMESCALEMOD", "-Wno-UNUSED", "-Wno-WIDTHEXPAND", "-Wno-WIDTHTRUNC",
    "-Wno-BLKSEQ", "-Wno-SYNCASYNCNET", "-Wno-DECLFILENAME", "-Wno-PINCONNECTEMPTY",
    str(SRC / "verif/tb/apu/apu_axi.vlt"), str(tmp_vlt),
    "-f", str(SRC / "corev_apu/apu/Flist.apu_vgtop"),
    str(SRC / "verif/tb/apu/tb_apu_mp_mem.sv"),
    str(SRC / "verif/tb/apu/tb_g6lc_apu_vgtop.sv"),
    "--top-module", "tb_g6lc_apu_vgtop", "-Mdir", "/tmp/unopt_check",
], env=env, capture_output=True, text=True)
unopt = [ln for ln in (p.stdout + "\n" + p.stderr).splitlines() if "UNOPTFLAT" in ln]
print(f"UNOPTFLAT lines: {len(unopt)}")
for ln in unopt[:80]:
    print("  " + ln)

print("\n=== Check assert-guard-hoist and assert-cone-gate opportunities on base/sim ===")
sys.path.insert(0, str(SRC / "verif/regress/remote"))
from g6lc_pack_assert_guard import lower_assert_guard
from g6lc_pack_assert_cone import compute_assert_only_vars, lower_assert_cone
guard_hits = 0
guard_tus = 0
for f in sorted(sim.glob("*__DepSet_*.cpp")):
    if "__Slow" in f.name: continue
    _, h = lower_assert_guard(f.read_text(errors="replace"))
    if h:
        guard_hits += h; guard_tus += 1
print(f"assert-guard-hoist: {guard_hits} hits across {guard_tus} fast TUs")
# Check assert-cone-gate per class
for hdr in sorted(sim.glob("Vtb_g6lc_apu_vgtop_*.h")):
    cls = hdr.stem
    if cls.endswith("__Syms") or cls.endswith("__Dpi"): continue
    cls_tus = [f.read_text(errors="replace") for f in sim.glob(f"{cls}__DepSet_*.cpp") if "__Slow" not in f.name]
    if not cls_tus: continue
    ext_tus = [f.read_text(errors="replace") for f in sim.glob("*__DepSet_*.cpp") if not f.name.startswith(cls + "__DepSet_")]
    dead = compute_assert_only_vars(hdr.read_text(errors="replace"), cls_tus, ext_tus)
    if dead:
        print(f"assert-cone-gate {cls}: {len(dead)} dead vars: {sorted(dead)[:10]}")
