#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Screen the live MC8 + Storamic build and independent AI/peripheral leaves.

Input: capture_cfg.py's mc-param-map.json for the 256 MiB no-boot-clear
checkpoint build. This is structural screening, not elaborated reachability
or STA. Keep stitches and off-flist modules visible, not folded into passes.
"""
import argparse
import hashlib
import json
import math
import subprocess
from pathlib import Path


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[3]
APU = ROOT / "build-platform/workspace/hyp/hyp_redesign_corev_apu_8fo4/corev_apu"
DEFINES = ("VERILATOR", "G6LC_HYP8_MC", "G6LC_SIM_SNAPSHOT", "G6LC_SIM_NO_HIER_TRACE",
           "G6LC_STORAMIC_MODEL", "G6LC_STORAMIC_CKPT", "G6LC_STORAMIC_CKPT_NO_BOOT_CLEAR",
           "G6LC_STORAMIC_CKPT_WORDS=33554432")


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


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
    # Keep the manifest order. The simulation flist intentionally omits
    # independent CAN and AI blocks; do not imply that they are wired in.
    extra = sorted({p for d in ("ai_island", "can", "net", "usb", "pcie")
                    for p in (APU / d).glob("*.sv")} - set(sources),
                   key=lambda p: (not p.name.endswith("_pkg.sv"), p))
    return sources, extra, flags


def report(board):
    modules = {m["id"]: m for m in board["modules"]}
    groups = {"all": [], "stitches": [], "pmu": [], "ai": [], "net": [], "usb": [],
              "can": [], "pcie": [], "storamic": [], "l2_cache": [], "l3_cache": []}
    for path in board["paths"]:
        if path["multi_cycle"]:
            continue
        module = modules[path["module_id"]]
        name = module["name"]
        entry = (path["total_fo4"], name, path["path_id"])
        groups["all"].append(entry)
        parts = Path(module["file"].replace("\\", "/")).parts
        for group in ("net", "usb", "can", "pcie", "l2_cache", "l3_cache"):
            if group in parts:
                groups[group].append(entry)
        if "ai_island" in parts or "cvxif_g6lc_ai" in parts or name.startswith("g6lc_ai_"):
            groups["ai"].append(entry)
        if "hyp_redesign_storamic_8fo4" in parts or "storamic" in parts:
            groups["storamic"].append(entry)
        if name == "g6lc_ai_pmu_rate":
            groups["pmu"].append(entry)
    for p in board["cross_module_paths"]:
        groups["stitches"].append((p["total_fo4"], p["parent_module"] + "/" + p["child_module"], p["path_id"]))
    result = {}
    for group, paths in groups.items():
        if not paths or not all(math.isfinite(p[0]) for p in paths):
            raise ValueError(f"missing or invalid {group} paths")
        worst = max(paths)
        over = sorted((p for p in paths if p[0] >= 20.0), reverse=True)
        result[group] = dict(paths=len(paths), peak=worst, at_least_20=over)
        print(f"{group:12} paths={len(paths):5} >=20={len(over):4} peak={worst[0]:.6f} {worst[1]}")
    return result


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
    identity = dict(argv=cmd, tool=digest(args.tool), params=digest(args.param_map),
                    flist_count=len(sources), additional=[p.name for p in extra],
                    inputs={p.relative_to(ROOT).as_posix(): digest(p) for p in sources + extra})
    (out / "identity.json").write_text(json.dumps(identity, indent=2))
    with (out / "screen.log").open("wb") as log:
        subprocess.run(cmd, cwd=ROOT, stdout=log, stderr=subprocess.STDOUT, check=True)
    data = json.loads(board.read_bytes())
    if data["skipped_files"] or len(data["files"]) != len(sources + extra):
        raise ValueError("partial timing board")
    result = report(data)
    (out / "summary.json").write_text(json.dumps(dict(board_sha256=digest(board), groups=result), indent=2))
    return int(any(g["at_least_20"] for g in result.values()))


if __name__ == "__main__":
    raise SystemExit(main())
