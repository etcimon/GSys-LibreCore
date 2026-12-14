#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Check scheduled receiver resolution and the reviewed resident FMA contract."""
import argparse
from copy import deepcopy
from pathlib import Path
import subprocess
import tempfile

from g6lc_jit_lzc import compiler_slots
from g6lc_owners import analyze


def fixture(compiler):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        source = root / "top.sv"
        source.write_text("""
module leaf(input logic clk, input logic [95:0] d, output logic [95:0] q);
  always_ff @(posedge clk) q <= {q[95], d[94:0]};
endmodule
module top(input logic clk, input logic [95:0] a,b, output logic [95:0] x,y);
  leaf l0(clk,a,x);
  leaf l1(clk,b,y);
endmodule
""")
        def generate(name, *args):
            out = root / name
            subprocess.run([compiler, "--cc", "--top-module", "top", "--Mdir", out,
                            "-fno-inline", *args, source], check=True)
            return {p.name: p.read_bytes() for p in out.iterdir() if p.suffix in (".cpp", ".h")}

        base = generate("base")
        assert base and not list((root / "base").glob("*owners.tsv"))
        assert generate("on", "--dumpi-sentinelowners", "1") == base
        with next((root / "on").glob("*owners.tsv")).open() as stream:
            graph = analyze(stream)
        assert graph["functions"] > 0
        generate("threads", "--threads", "2", "--dumpi-sentinelowners", "1")
        assert not list((root / "threads").glob("*owners.tsv"))


def receivers():
    lines = """sentinel-owners-1
F 0 root 0 1
C 1 (&vlSymsp->A)
C 2 (&vlSymsp->A)
C 3 (&vlSymsp->B)
F 1 leaf___nba_produce 0 1
V 1 x this W -1 0 1 -
F 2 leaf___nba_consume 0 1
V 1 x this R -1 0 1 -
V 2 y this W -1 0 1 -
F 3 leaf___nba_other 0 1
V 1 x this W -1 0 1 -
"""
    def screen(text):
        data = text.replace(" -\n", " \n").replace(" ", "\t")
        return analyze(iter(data.splitlines(True)))["regions"][1]

    assert screen(lines)["producers"] == {"leaf___nba_produce": ["x"]}
    same = screen(lines.replace("->B", "->A"))
    assert "producer-count" in same["barriers"]
    ambiguous = screen(lines.replace("F 1 ", "C 3 (&vlSymsp->A)\nF 1 "))
    assert ambiguous["unresolved"] == ["x"]


def contract(path):
    with path.open() as stream:
        regions = analyze(stream)["regions"]
    slots, cold = compiler_slots(regions)
    assert len(slots) == 64 and len(cold) == 34
    for key, value in (("feedback", []), ("producers", {}), ("shared", []),
                       ("receiver", "wrong"), ("unresolved", ["alias"])):
        changed = deepcopy(regions)
        row = next(r for r in changed if slots.get(r["function"], (None, None))[1] == 1)
        row[key] = value
        try:
            compiler_slots(changed)
        except ValueError:
            continue
        raise AssertionError(f"accepted altered {key}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("compiler", type=Path)
    parser.add_argument("dump", type=Path)
    args = parser.parse_args()
    receivers()
    contract(args.dump)
    fixture(args.compiler.resolve())
    print("receiver aliasing, FMA mutations, neutral output and thread exclusion passed")
