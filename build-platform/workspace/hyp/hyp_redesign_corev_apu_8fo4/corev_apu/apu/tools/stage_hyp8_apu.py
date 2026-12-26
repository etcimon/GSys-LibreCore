#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Read-only Hyp8 source closure check. Never refresh independent RTL from upstream."""
import argparse
from pathlib import Path
import subprocess


ROOT = Path(__file__).resolve().parents[3]
CORE = ROOT.parent / "hyp_redesign_core_8fo4"
APU = ROOT / "corev_apu/apu"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="check local dependencies (default)")
    parser.add_argument("--inventory", action="store_true", help="also compare tracked source names, not contents")
    args = parser.parse_args()
    errors = []
    lists = sorted(APU.glob("Flist*"))
    if not lists:
        errors.append("missing APU leaf file lists")
    sim = ROOT / "Flist.hyp8_sim_venus_dp"
    lists += [ROOT / "Flist.hyp8_venus_dp", ROOT / "Flist.hyp8_apu_venus_overlay", sim]
    defines = set()
    refs = {}
    for flist in lists:
        private = set()
        for number, line in enumerate(flist.read_text(encoding="utf-8").splitlines(), 1):
            item = line.strip().removeprefix("+incdir+").removeprefix("-f ").strip()
            if item.startswith("+define+"):
                if flist == sim:
                    defines.add(item.removeprefix("+define+"))
            elif item and not item.startswith(("//", "#")):
                if "/apu/fpnew/" in item:
                    private.add(Path(item).name)
                item = item.replace("${CVA6_REPO_DIR}/build-platform/workspace/hyp/", str(ROOT.parent) + "/")
                refs.setdefault(item, f"{flist.name}:{number}")
        if flist.parent == ROOT or flist.name in {"Flist.apu_rast", "Flist.apu_shwave"}:
            for unit in ("fma", "cast_multi"):
                if f"g6lc_apu_fpnew_{unit}.sv" not in private:
                    errors.append(f"{flist.name}: missing APU latency variant for {unit}")
    for define in {"G6LC_APU", "G6LC_APU_VENUS", "G6LC_DP"} - defines:
        errors.append(f"{sim.name}: missing {define}")
    allowed = (ROOT, CORE, ROOT.parent / "hyp_redesign_storamic_8fo4")
    for item, where in refs.items():
        name = item.replace("${CVA6_REPO_DIR}", str(ROOT)).replace(
            "${HYP_APU_DIR}", str(ROOT)).replace("${HYP_CORE_DIR}", str(CORE))
        path = Path(name).resolve()
        if not any(path.is_relative_to(base) for base in allowed) or not path.exists():
            errors.append(f"{where}: missing or non-Hyp dependency: {item}")
    vectors = ROOT / "verif/tb/apu/sh_vectors"
    inputs = {p.stem for p in vectors.glob("*.hex")}
    if not inputs or inputs != {p.stem for p in vectors.glob("*.exp")}:
        errors.append("missing or unpaired shader oracle vectors")
    if args.inventory:
        source = ROOT.parents[3]
        names = subprocess.check_output(
            ["git", "ls-files", "-z", "--", "corev_apu/apu", "corev_apu/dp", "corev_apu/hdmi"],
            cwd=source, text=True).split("\0")
        errors.extend(f"missing: {name}" for name in names if name and not (ROOT / name).is_file())
    if errors:
        raise SystemExit("\n".join(errors))
    print(f"Hyp8: {len(lists)} file lists, {len(refs)} references, {len(inputs)} shader pairs OK")


if __name__ == "__main__":
    main()
