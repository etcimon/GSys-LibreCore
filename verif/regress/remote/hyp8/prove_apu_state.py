#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Prove reset and one-step induction for the Hyp8 banked APU leaves.

Run through the proxy on two staged source directories (gold and gate).
Each contains config_pkg.sv, g6lc_apu_cfg_pkg.sv, g6lc_apu_pkg.sv and
g6lc_apu_<leaf>.sv. Use a fresh output directory. No input protocol
assumptions: outputs and the entire mapped state must agree every cycle.
"""
import argparse
import hashlib
import json
import re
import shutil
import subprocess
from pathlib import Path


LEAVES = ("vcd", "vci", "vam", "vnd", "vgp", "vxi", "gnh", "vgpu_avail")
PACKAGES = ("config_pkg.sv", "g6lc_apu_cfg_pkg.sv", "g6lc_apu_pkg.sv")


def state_vector(module, reference):
    nets = module["netnames"]
    bits = []
    for name, width in reference.items():
        if name in nets:
            field = nets[name]["bits"]
        elif name == "gen_on.cs_q":
            # Slang puts index zero at the MSB of an ascending unpacked
            # array. Yosys JSON lists bits least significant first.
            field = [bit for i in reversed(range(width // 128))
                     for bit in nets[f"gen_on.cs_b{i}_q"]["bits"]]
        else:
            # GNH live_q is a packed mask; the other slot arrays ascend.
            slots = range(32) if name == "gen_on.live_q" else reversed(range(32))
            suffix = name.removeprefix("gen_on.")
            field = [bit for i in slots
                     for bit in nets[f"gen_on.g_slots[{i}].s_{suffix}"]["bits"]]
        if len(field) != width:
            raise ValueError(f"state width mismatch for {name}")
        bits.extend(field)
    flops = [c for c in module["cells"].values() if "ff" in c["type"]]
    if not flops or not bits:
        raise ValueError("empty state mapping")
    missing = {bit for cell in flops for bit in cell["connections"]["Q"]} - set(bits)
    if missing:
        raise ValueError(f"unmapped register bits: {len(missing)}")
    return bits


def cut_state(design, side):
    """Expose the transition function after Yosys has folded enables into D."""
    module = design["modules"][side]
    ports = module["ports"]
    state = ports["stateproof"]["bits"]
    transitions = {}
    for name, cell in list(module["cells"].items()):
        if "ff" not in cell["type"]:
            continue
        pins, params = cell["connections"], cell["parameters"]
        if (cell["type"] != "$adff" or pins["CLK"] != ports["clk_i"]["bits"]
                or pins["ARST"] != ports["rst_ni"]["bits"]
                or int(params["CLK_POLARITY"], 2) != 1 or int(params["ARST_POLARITY"], 2)):
            raise ValueError(f"unexpected clock or reset on {name}")
        reset = params["ARST_VALUE"][::-1]
        if set(reset) - {"0", "1"}:
            raise ValueError(f"undefined reset on {name}")
        for q, d, r in zip(pins["Q"], pins["D"], reset, strict=True):
            if q in transitions:
                raise ValueError("duplicate register driver")
            transitions[q] = (d, r)
        del module["cells"][name]
    if len(state) != len(transitions) or set(state) != set(transitions):
        raise ValueError("incomplete or aliased state")
    # Asynchronous reset overrides D. The separate reset proof covers
    # outputs under reset; compare D only on non-reset clock edges.
    rst, = ports["rst_ni"]["bits"]
    for cell in module["cells"].values():
        for pin, bits in cell["connections"].items():
            if cell["port_directions"][pin] == "input":
                cell["connections"][pin] = ["1" if b == rst else b for b in bits]
    next_bits, reset_bits = zip(*(transitions[q] for q in state))
    ports["state_in"] = {"direction": "input", "bits": state}
    module["netnames"]["state_in"] = {"hide_name": 0, "bits": state, "attributes": {}}
    ports["stateproof"]["bits"] = list(next_bits)
    module["netnames"]["stateproof"]["bits"] = list(next_bits)
    return reset_bits


def prove(args, leaf):
    work = args.out / leaf
    work.mkdir()
    top = "g6lc_apu_" + leaf
    files = (*PACKAGES, top + ".sv")
    hashes = {}
    script = []
    for side in ("gold", "gate"):
        (work / side).mkdir()
        for name in files:
            path = Path(side) / name
            shutil.copyfile(getattr(args, side) / name, work / path)
            hashes[path.as_posix()] = hashlib.sha256((work / path).read_bytes()).hexdigest()
        paths = " ".join(f"{side}/{name}" for name in files)
        script.extend([
            f"read_slang -DSYNTHESIS -GEnable=1 {paths} --top {top}",
            f"prep -top {top} -flatten",
            "select -assert-none t:$dlatch* t:$_DLATCH_*",
            "memory_map", "opt -fast", f"rename {top} {side}",
            f"write_json {side}.json", "design -reset",
        ])
    (work / "hashes.json").write_text(json.dumps(hashes, indent=2))

    def run(stage, lines):
        (work / f"{stage}.ys").write_text("\n".join(lines) + "\n")
        with (work / f"{stage}.log").open("wb") as log:
            subprocess.run([args.yosys, "-Q", "-s", f"{stage}.ys"], cwd=work,
                           stdout=log, stderr=subprocess.STDOUT, timeout=args.timeout, check=True)

    run("elaborate", script)
    for side in ("gold", "gate"):
        design = json.loads((work / f"{side}.json").read_bytes())
        module = design["modules"][side]
        if side == "gold":
            reference = {name: len(net["bits"]) for name, net in sorted(module["netnames"].items())
                         if not net["hide_name"] and name.endswith("_q")}
        bits = state_vector(module, reference)
        module["ports"]["stateproof"] = {"direction": "output", "bits": bits}
        module["netnames"]["stateproof"] = {"hide_name": 0, "bits": bits, "attributes": {}}
        (work / f"{side}.mapped.json").write_text(json.dumps(design))

    if leaf == "gnh":
        # Sharing Q inputs avoids asking SAT to rediscover 2085 equalities.
        run("reset", [
            "read_json gold.mapped.json", "read_json gate.mapped.json",
            "miter -equiv -flatten gold gate miter", "hierarchy -top miter",
            "async2sync", "opt -full", "select -assert-count 1 w:trigger",
            "sat -verify -seq 1 -set-at 1 in_rst_ni 0 -prove trigger 0 miter",
        ])
        run("unmap", [line for side in ("gold", "gate") for line in (
            f"read_json {side}.mapped.json", "dffunmap",
            f"write_json {side}.unmapped.json", "design -reset")])
        resets = {}
        for side in ("gold", "gate"):
            design = json.loads((work / f"{side}.unmapped.json").read_bytes())
            resets[side] = cut_state(design, side)
            (work / f"{side}.comb.json").write_text(json.dumps(design))
        if resets["gold"] != resets["gate"]:
            raise ValueError("reset state mismatch")
        run("step", [
            "read_json gold.comb.json", "read_json gate.comb.json",
            "miter -equiv -flatten gold gate miter", "hierarchy -top miter",
            "check -assert", "select -assert-none t:*ff* t:*latch*",
            "setundef -anyseq", "techmap", "opt -fast", "aigmap", "opt_clean",
            "select -assert-count 1 w:trigger", "write_aiger -miter step.aig",
        ])
        with (work / "step.abc").open("wb") as log:
            subprocess.run([str(Path(shutil.which(args.yosys)).resolve().with_name("yosys-abc")),
                            "-c", "read_aiger step.aig; print_stats; &get; &dch; &put; sat"],
                           cwd=work, stdout=log, stderr=subprocess.STDOUT,
                           timeout=args.timeout, check=True)
        verdict = (work / "step.abc").read_text()
        if (not re.search(r"i/o =\s*\d+/\s*1\s+lat =\s*0\b", verdict)
                or not re.search(r"^UNSATISFIABLE\b", verdict, re.MULTILINE)):
            raise ValueError("transition miter not proved; see step.abc")
        return

    # Reset establishes the invariant. The second SAT query starts in
    # arbitrary matching state and leaves reset and all inputs unrestricted.
    run("prove", [
        "read_json gold.mapped.json", "read_json gate.mapped.json",
        "miter -equiv -flatten gold gate miter", "hierarchy -top miter",
        "async2sync", "opt -full", "select -assert-count 1 w:trigger",
        "sat -verify -seq 1 -set-at 1 in_rst_ni 0 -prove trigger 0 miter",
        "sat -verify -seq 2 -set-at 1 trigger 0 -prove-skip 1 -prove trigger 0 "
        "-dump_vcd counterexample.vcd miter",
    ])
    if (work / "prove.log").read_bytes().count(b"SAT proof finished - no model found: SUCCESS") != 2:
        raise ValueError("missing base or step verdict")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("gold", "gate", "out"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--yosys", default="/opt/testharness/toolchains/formal/bin/yosys")
    parser.add_argument("--timeout", type=int, default=600)
    parser.add_argument("--leaves", choices=LEAVES, nargs="+", default=LEAVES)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=False)
    failed = False
    for leaf in args.leaves:
        try:
            prove(args, leaf)
        except (ValueError, KeyError, OSError, subprocess.SubprocessError) as exc:
            failed = True
            print(f"{leaf}: NOT PROVED: {exc}", flush=True)
        else:
            print(f"{leaf}: PASS reset and induction", flush=True)
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
