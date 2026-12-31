#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Screen the live MC8 + Storamic build and independent AI/peripheral leaves.

Input: capture_cfg.py's mc-param-map.json for the 256 MiB no-boot-clear
checkpoint build. This is structural screening, not elaborated reachability
or STA. Heuristic multi-cycle tags do not establish timing exceptions.
Keep stitches and off-flist modules visible, not folded into passes.
"""
import argparse
import hashlib
import json
import math
import os
import re
import subprocess
from pathlib import Path


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
HYP_CORE = ROOT / "build-platform/workspace/hyp/hyp_redesign_core_8fo4"
HYP_APU = ROOT / "build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4"
APU = HYP_APU / "corev_apu"
DEFINES = ("VERILATOR", "G6LC_HYP8_MC", "G6LC_SIM_SNAPSHOT", "G6LC_SIM_NO_HIER_TRACE",
           "G6LC_STORAMIC_MODEL", "G6LC_STORAMIC_CKPT", "G6LC_STORAMIC_CKPT_NO_BOOT_CLEAR",
           "G6LC_STORAMIC_CKPT_WORDS=33554432")

# Non-silicon verification / trace-observer modules present on Flist.hyp8_mc_sim
# solely for simulation harnesses. Excluded from silicon closure gates, kept
# recorded under summary["informational"]["excluded_test_only"].
TEST_ONLY_MODULES = frozenset({
    "g6lc_rvfi",
    "g6lc_rvfi_probes",
    "g6lc_testharness",
    "SimJTAG",
    "SimDTM",
    "mock_uart",
    "g6lc_Storamic_sim_mem",
    "g6lc_storamic_sim_mem",
    "g6lc_apu_th",
    "g6lc_apu_th_load",
    "copro_alu",
    "instr_decoder",
    "cva6_cvxif_example",
    "te_packet_emitter",
    "te_priority",
    "te_filter",
    "te_resync_counter",
    "iti",
})

# Synthesizable modules uninstantiated in the default MC8 profile (DCacheType=2
# HPDCache, RVZCMP=0, XLEN=64, G6LC_AI_DRAM_ISLAND_PORT unset) but selectable via
# g6lc config_pkg or Storamic/uncore configuration parameters.
CONFIG_SELECTABLE_MODULES = frozenset({
    "g6lc_apu_xbar_hart",
    "wt_dcache",
    "wt_dcache_ctrl",
    "wt_dcache_mem",
    "wt_dcache_missunit",
    "wt_dcache_wbuffer",
    "wt_dcache_wbuffer_leg",
    "wt_axi_adapter",
    "std_nbdcache",
    "std_cache_subsystem",
    "cache_ctrl",
    "miss_handler",
    "axi_adapter_arbiter",
    "axi_dw_downsizer",
    "axi_dw_upsizer",
    "id_queue",
    "macro_decoder",
    "pa_fpu_dp",
    "g6lc_pma_zi",
    "g6lc_za64rs",
    "axi_lite_to_reg",
    "axi_lite_to_reg_intf",
    "find_first_one",
    "hpdcache_sram_1rw",
    "hpdcache_sram_wbyteenable_1rw",
    "tc_sram_wrapper",
})


def is_test_only_module(module):
    name = module["name"]
    norm = module["file"].replace("\\", "/")
    # The timing frontend attributes this included RTL to the harness.
    if name == "g6lc_apu_xbar_hart":
        return False
    if name in TEST_ONLY_MODULES:
        return True
    parts = Path(norm).parts
    return ("verif" in parts or "tb" in parts or "cvxif_example" in parts
            or name.endswith("_fixture"))


def is_config_selectable_module(module, off_flist_files=frozenset()):
    name = module["name"]
    norm = module["file"].replace("\\", "/")
    parts = Path(norm).parts
    return (name in CONFIG_SELECTABLE_MODULES
            or Path(module["file"]).resolve() in off_flist_files
            or "apu" in parts or "dp" in parts or "hdmi" in parts)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def include_hashes(sources, flags):
    """Pin literal include dependencies without adding duplicate compilation units."""
    dirs = [Path(flag[2:]) for flag in flags if flag.startswith("-I")]
    pending = [p.resolve() for p in sources]
    seen = set(pending)
    hashes = {}
    while pending:
        path = pending.pop()
        text = path.read_text(encoding="utf-8", errors="replace")
        for name in re.findall(r'^\s*`include\s+"([^"\n]+)"', text, re.MULTILINE):
            # Pin every possible resolution, including shadowed headers.
            # Inactive OpenPiton/UVM branches can reference absent files.
            for directory in (path.parent, *dirs):
                candidate = directory / name
                if candidate.is_file():
                    resolved = candidate.resolve()
                    if resolved not in seen:
                        seen.add(resolved)
                        pending.append(resolved)
                        hashes[resolved.relative_to(ROOT).as_posix()] = digest(resolved)
    return hashes


def check_files(board, sources):
    expected = {path.resolve() for path in sources}
    actual = {Path(f["path"]).resolve() for f in board["files"]}
    if (board["skipped_files"] or len(board["files"]) != len(sources)
            or len(expected) != len(sources) or expected != actual
            or not all(f["parse_ok"] for f in board["files"])):
        raise ValueError("partial or mismatched timing board")


def venus_entries():
    for raw in (HYP_APU / "Flist.hyp8_venus_dp").read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if line and not line.startswith(("//", "#")):
            yield line.replace("${HYP_APU_DIR}", HYP_APU.as_posix()).replace(
                "${HYP_CORE_DIR}", HYP_CORE.as_posix())


def inputs():
    sources = []
    flags = ["-D" + d for d in DEFINES]
    for raw in (HERE / "Flist.hyp8_mc_sim").read_text(encoding="utf-8").splitlines():
        line = raw.strip().replace("${CVA6_REPO_DIR}", ROOT.as_posix())
        if not line or line.startswith("#"):
            continue
        if line.startswith("+incdir+"):
            flags.append("-I" + line[8:])
        elif line.startswith("+define+"):
            flags.append("-D" + line[8:])
        elif Path(line).is_file():
            sources.append(Path(line))
        else:
            raise ValueError(f"unresolved MC8 input: {line}")
    if not {"-DG6LC_NET", "-DG6LC_FETCH_B"}.issubset(flags):
        raise ValueError("missing MC8 network or fetch define")

    # Preserve ordered Venus-DP / APU dependency manifest + off-flist selectable RTL.
    ordered_extra = []
    seen = {p.resolve() for p in sources}

    def add_extra(p: Path):
        rp = p.resolve()
        if p.is_file() and rp not in seen:
            seen.add(rp)
            ordered_extra.append(p)

    for inc in (
        APU / "apu/include",
        APU / "register_interface/include",
    ):
        inc_flag = "-I" + inc.as_posix()
        if inc_flag not in flags:
            flags.append(inc_flag)

    for raw in (HYP_APU / "Flist.hyp8_sim_venus_dp").read_text(encoding="utf-8").splitlines():
        if raw.strip().startswith("+define+"):
            flag = "-D" + raw.strip()[8:]
            if flag not in flags:
                flags.append(flag)

    for line in venus_entries():
        if line.startswith("+incdir+"):
            inc_flag = "-I" + line[8:].rstrip("/")
            if inc_flag not in flags:
                flags.append(inc_flag)
        else:
            if not Path(line).is_file():
                raise ValueError(f"unresolved Venus input: {line}")
            add_extra(Path(line))

    # Short names and vgpu prefixes also identify real engines (MMU, rsurf dependencies).
    for p in sorted((APU / "apu").rglob("*.sv")):
        add_extra(p)

    # Independent peripheral/display blocks + off-flist g6lc/Storamic/common_cells leaves:
    cc_dir = HYP_CORE / "third_party/vendor/pulp-platform/common_cells/src"
    selectable_candidates = (
        sorted(cc_dir.glob("*_pkg.sv"))
        + sorted(p for d in ("ai_island", "can", "net", "usb", "pcie", "dp", "hdmi") for p in (APU / d).glob("*_pkg.sv"))
        + sorted(p for d in ("ai_island", "can", "net", "usb", "pcie", "dp", "hdmi") for p in (APU / d).glob("*.sv"))
        + [
            HYP_CORE / "core/g6lc_pma_zi.sv",
            HYP_CORE / "core/g6lc_za64rs.sv",
            HYP_CORE / "third_party/common/local/util/find_first_one.sv",
            HYP_CORE / "third_party/common/local/util/hpdcache_sram_1rw.sv",
            HYP_CORE / "third_party/common/local/util/hpdcache_sram_wbyteenable_1rw.sv",
            HYP_CORE / "third_party/common/local/util/tc_sram_fpga_wrapper.sv",
            APU / "register_interface/src/axi_lite_to_reg.sv",
        ]
        + sorted(cc_dir.glob("*.sv"))
    )
    for p in selectable_candidates:
        add_extra(p)
    return sources, ordered_extra, flags


def summarize_bucket(paths):
    if not paths:
        return dict(paths=0, peak=None, at_least_20=[])
    if not all(math.isfinite(p[0]) for p in paths):
        raise ValueError("non-finite FO4 path")
    worst = max(paths)
    over = sorted((p for p in paths if p[0] >= 20.0), reverse=True)
    return dict(paths=len(paths), peak=worst, at_least_20=over)


def report(board, off_flist_files=frozenset()):
    modules = {m["id"]: m for m in board["modules"]}
    # File ownership, not instance reachability. Keep both partitions gated.
    venus = {Path(line).resolve() for line in venus_entries() if not line.startswith("+")}
    apu_bucket = {
        mid: "apu_venus_flist" if Path(m["file"]).resolve() in venus else "apu_off_flist"
        for mid, m in modules.items() if "apu" in Path(m["file"].replace("\\", "/")).parts
    }
    groups = {
        "synthesizable_all": [],
        "silicon_live": [],
        "config_selectable": [],
        "apu": [],
        "apu_venus_flist": [],
        "apu_off_flist": [],
        "pmu": [],
        "ai": [],
        "net": [],
        "usb": [],
        "can": [],
        "pcie": [],
        "storamic": [],
        "l2_cache": [],
        "l3_cache": [],
    }
    excluded_test_only = []
    tagged = []
    untagged = []
    for path in board["paths"]:
        module = modules[path["module_id"]]
        name = module["name"]
        entry = (path["total_fo4"], name, path["path_id"])
        if is_test_only_module(module):
            excluded_test_only.append(entry)
            continue
        groups["synthesizable_all"].append(entry)
        # A module-name match or an expensive atomic operator can set this
        # flag. Neither proves that the destination can wait another cycle.
        (tagged if path["multi_cycle"] else untagged).append(entry)
        if path["module_id"] in apu_bucket:
            groups[apu_bucket[path["module_id"]]].append(entry)
        if is_config_selectable_module(module, off_flist_files):
            groups["config_selectable"].append(entry)
        else:
            groups["silicon_live"].append(entry)
        parts = Path(module["file"].replace("\\", "/")).parts
        for group in ("apu", "net", "usb", "can", "pcie", "l2_cache", "l3_cache"):
            if group in parts:
                groups[group].append(entry)
        if "ai_island" in parts or "cvxif_g6lc_ai" in parts or name.startswith("g6lc_ai_"):
            groups["ai"].append(entry)
        if "hyp_redesign_storamic_8fo4" in parts or "storamic" in parts:
            groups["storamic"].append(entry)
        if name == "g6lc_ai_pmu_rate":
            groups["pmu"].append(entry)

    # Note (ALGORITHMS-EXPERTS.md A57): cross_module_paths are computed in lower.rs
    # before classify_and_adjust_paths deflation; record non-test stitches as
    # informational telemetry rather than direct post-classification module FO4.
    mod_by_name = {m["name"]: m for m in board["modules"]}
    raw_stitches = []
    for p in board["cross_module_paths"]:
        pm = mod_by_name.get(p["parent_module"])
        cm = mod_by_name.get(p["child_module"])
        if (pm and is_test_only_module(pm)) or (cm and is_test_only_module(cm)):
            continue
        raw_stitches.append((p["total_fo4"], p["parent_module"] + "/" + p["child_module"], p["path_id"]))

    result = {}
    for group, paths in groups.items():
        if not paths or not all(math.isfinite(p[0]) for p in paths):
            raise ValueError(f"missing or invalid {group} paths")
        s = summarize_bucket(paths)
        result[group] = s
        print(f"{group:18} paths={s['paths']:5} >=20={len(s['at_least_20']):4} peak={s['peak'][0]:.6f} {s['peak'][1]}")

    info = {
        "synthesizable_tagged": summarize_bucket(tagged),
        "synthesizable_untagged": summarize_bucket(untagged),
        "excluded_test_only": summarize_bucket(excluded_test_only),
        "raw_pre_classification_stitches": summarize_bucket(raw_stitches),
    }
    print(f"multi_cycle tagged paths={len(tagged):5} "
          f">=20={len(info['synthesizable_tagged']['at_least_20']):4} (included)")
    ex = info["excluded_test_only"]
    if ex["peak"]:
        print(f"{'excluded_test_only':18} paths={ex['paths']:5} >=20={len(ex['at_least_20']):4} peak={ex['peak'][0]:.6f} {ex['peak'][1]} (non-silicon, excluded)")
    return result, info


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("param_map", type=Path)
    parser.add_argument("out", type=Path, help="fresh results directory")
    parser.add_argument("--tool", type=Path, required=True)
    args = parser.parse_args()
    params = json.loads(args.param_map.read_bytes())
    for key, expected in dict(NrCores=4, NrHarts=2, XLEN=64, HwPrefetchEn=1, L2En=1,
                              L3En=1, L2PrefetchEn=1, L3PrefetchEn=1, StoramicEn=1,
                              StoramicIoEn=1, StoramicCheckpointEn=1).items():
        if params["G6LCCfg." + key] != expected:
            raise ValueError(f"wrong MC8 configuration: {key}")
    sources, extra, flags = inputs()
    out = args.out.resolve()
    out.mkdir(parents=True, exist_ok=False)
    manifest = out / "mc8.f"
    manifest.write_text("".join(p.as_posix() + "\n" for p in sources + extra), encoding="utf-8")
    board = out / "board.json"
    cmd = [str(args.tool.resolve()), "analyze", "--all-modules", "--param-map",
           str(args.param_map.resolve()), "--stages", "--assume-xlen", "64",
           "--package-mode", "packages", "--target-mhz", "5000", "--fo4-ps", "20",
           "--budget-margin", "0.2", *flags, "--files-from", str(manifest), "--json-out", str(board)]
    manifests = [HERE / "Flist.hyp8_mc_sim", HYP_APU / "Flist.hyp8_sim_venus_dp",
                 HYP_APU / "Flist.hyp8_venus_dp"]
    # The expanded Venus syntax trees overflow Rust's default worker stack
    # on Windows (STATUS_STACK_OVERFLOW, before the first report line).
    env = os.environ.copy()
    env.setdefault("RUST_MIN_STACK", str(64 * 1024 * 1024))
    identity = dict(argv=cmd, tool=digest(args.tool), params=digest(args.param_map),
                    rust_min_stack=env["RUST_MIN_STACK"],
                    includes=include_hashes(sources + extra, flags),
                    generated_flist=digest(manifest),
                    manifests={p.relative_to(ROOT).as_posix(): digest(p) for p in manifests},
                    flist_count=len(sources), additional=[p.name for p in extra],
                    inputs={p.relative_to(ROOT).as_posix(): digest(p) for p in sources + extra})
    (out / "identity.json").write_text(json.dumps(identity, indent=2))
    with (out / "screen.log").open("wb") as log:
        subprocess.run(cmd, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT, check=True)
    changed = [name for kind in ("inputs", "manifests") for name, sha in identity[kind].items()
               if not (ROOT / name).is_file() or digest(ROOT / name) != sha]
    if digest(manifest) != identity["generated_flist"]:
        raise ValueError("generated timing file list changed during analysis")
    if include_hashes(sources + extra, flags) != identity["includes"]:
        raise ValueError("timing include dependencies changed during analysis")
    if changed or digest(args.param_map) != identity["params"] or digest(args.tool) != identity["tool"]:
        raise ValueError(f"timing inputs, parameters or tool changed during analysis: {changed}")
    data = json.loads(board.read_bytes())
    check_files(data, sources + extra)
    off_flist = frozenset(
        p.resolve() for p in extra
        if not any(seg in p.parts for seg in ("ai_island", "can", "net", "usb", "pcie"))
    )
    result, info = report(data, off_flist)
    (out / "summary.json").write_text(
        json.dumps(dict(board_sha256=digest(board), groups=result, informational=info), indent=2)
    )
    return int(any(g["at_least_20"] for g in result.values()))


if __name__ == "__main__":
    raise SystemExit(main())
