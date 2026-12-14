#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Remote scratch compiler: differential, feedback, output clobber and stale-key mutation."""
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from g6lc_epoch import analyze, generate
from g6lc_lineage import attribute, packed_context, packed_writes, spans, window_context
from g6lc_sentinel_dataflow import dataflow_index


class EpochTest(unittest.TestCase):
    def test_dynamic_select_is_not_a_static_slice(self):
        graphs = {"x": ("sha", {1: dict(op="MUX", bits=32), 2: dict(op="SHIFTL", bits=96)})}
        lines = ["// VL_WINDOWS x:1:MUX:32 x:2:SHIFTL:96", "a = b;", "// VL_WINDOWS_END",
                 "// VL_WINDOWS x:1:MUX:32", "c = d;", "// VL_WINDOWS_END"]
        index = {("u", n): refs for n, refs in spans(lines, graphs, "VL_WINDOWS")}
        plans = {("sha", 1): dict(op="MUX"), ("sha", 2): dict(op="SHIFTL")}
        report = window_context(plans, [(1, 9), (2, 5), (3, 4)], ["u:2", "u:5", "??:0"], index, 18)
        self.assertEqual(report["periods"], {"ambiguous": 9, "MUX": 5})
        self.assertEqual(report["outside_period"], 4)
        with self.assertRaises(ValueError):
            list(spans(["// VL_ROUTES x:1:SEL:32", "// VL_ROUTES_END"], graphs, "VL_ROUTES"))

    def test_inherited_route_does_not_become_surviving_origin(self):
        graphs = {"x": ("sha", {1: dict(op="SEL", bits=7), 2: dict(op="ADD", bits=8)})}
        lines = ["// VL_ROUTES x:1:SEL:7", "// VL_ORIGINS x:2:ADD:8", "a = b;",
                 "// VL_ORIGINS_END", "// VL_ROUTES_END",
                 "// VL_ROUTES x:1:SEL:7", "c = d;", "// VL_ROUTES_END"]
        direct = {("u", n): refs for n, refs in spans(lines, graphs)}
        routed = {("u", n): refs for n, refs in spans(lines, graphs, "VL_ROUTES")}
        samples = [(1, 7), (2, 11), (3, 13)]
        locations = ["u:3", "u:7 (discriminator 2)", "??:0"]
        self.assertEqual(attribute(samples, locations, direct)[0], {("sha", 2, "ADD", 8): 7})
        self.assertEqual(attribute(samples, locations, routed, overlap=direct)[0],
                         {("sha", 1, "SEL", 7): 11})
        for bad in ("x:1:SEL:8", "x:2:ADD:8"):
            with self.assertRaises(ValueError):
                list(spans(["// VL_ROUTES " + bad, "// VL_ROUTES_END"], graphs, "VL_ROUTES"))

    def test_shared_sum_rejects_width_boundary_and_shared_intermediate(self):
        nodes = [dict(id=i, op="VARPACKED", name=f"x{i}", bits=32, inputs=[],
                      file="sum.sv", line=i, module_refs=False, keep=False, external_refs=False)
                 for i in range(4)]
        for i, (a, b) in enumerate(((1, 3), (0, 4), (3, 2), (6, 0)), 4):
            nodes.append(dict(id=i, op="ADD", bits=32, inputs=[[0, a], [1, b]],
                              file="sum.sv", line=i))
        nodes.append(dict(id=8, op="OR", bits=32, inputs=[[0, 5], [1, 7]]))

        def banks():
            graph = dataflow_index(dict(vertices=nodes, phase="post", module="sum"))
            return [r for r in graph["regions"] if r["operation"] == "shared_addends"]

        bank, = banks()
        self.assertEqual(bank["common"], [0, 3])
        self.assertEqual(bank["varying"], [1, 2])
        self.assertFalse(bank["producer_frontier"]["epoch_proven"])
        nodes[4]["bits"] = 31
        self.assertFalse(banks())
        nodes[4]["bits"] = 32
        nodes.append(dict(id=9, op="NOT", bits=32, inputs=[[0, 4]]))
        self.assertFalse(banks())

    def test_interleaved_data_and_flags_do_not_duplicate_ip_weight(self):
        nodes = {i: dict(op="COND", bits=64, file="bus.sv", line=10) for i in range(3)}
        nodes[3] = dict(op="CONST", bits=2)
        nodes[4] = dict(op="VARPACKED", bits=132, name="response",
                        inputs=[[0, 1, 67], [1, 0, 1], [2, 3, 65]])
        nodes[5] = dict(nodes[4], name="other", inputs=[[0, 1, 1], [1, 2, 67]])
        banks = dict(packed_writes("graph", nodes))
        self.assertEqual(banks["graph", 4, 64]["offsets"], [1, 67])
        a, b, c = [("graph", i, "COND", 64) for i in range(3)]
        result = packed_context({a: 7, b: 11, ("different", 0, "COND", 64): 5},
                                {(a, c): 13, (a, ("graph", 3, "CONST", 2)): 2}, banks)
        self.assertEqual([r["period"] for r in result["ranked"]], [9, 0])
        self.assertEqual(result["ambiguous_period"], 24)
        self.assertEqual(result["other_marked_period"], 5)
        for offset in (64, 67, 131, -1):
            nodes[4]["inputs"][2][2] = offset
            self.assertNotIn(("graph", 4, 64), dict(packed_writes("graph", nodes)))

    def test_replicas_shared_lines_and_unknowns_conserve_weight(self):
        graphs = {"x": ("sha", {i: dict(op="AND", bits=8) for i in (1, 2)})}
        lines = ["// VL_ORIGINS x:1:AND:8 x:1:AND:8", "a = b;", "// VL_ORIGINS_END",
                 "// VL_ORIGINS x:1:AND:8 x:2:AND:8", "a = b;", "// VL_ORIGINS_END"]
        index = {("unit", n): refs for n, refs in spans(lines, graphs)}
        single, shared, outside = attribute([(10, 20), (11, 30), (12, 40)],
                                            ["unit:2", "unit:5 (discriminator 3)", "??:0"], index)
        self.assertEqual((sum(single.values()), sum(shared.values()), outside), (20, 30, 40))
        with self.assertRaises(ValueError):
            list(spans(["// VL_ORIGINS x:1:AND:32"], graphs))
        with self.assertRaises(ValueError):
            list(spans(lines[:-1], graphs))

    def test_feedback_and_barriers(self):
        stmt = ("    // VL_EPOCH q ops" + ".XOR" * 10 + " q x\n"
                "    vlSelf->q = vlSelf->q ^ vlSelf->x;\n    // VL_EPOCH_END\n")
        body = ("VL_INLINE_OPT void V___nba_test(V* vlSelf) {\n" + stmt * 2
                + "    effect();\n" + stmt + "}")
        functions = {}
        analyze(body, "test.cpp", functions)
        a, b, c = functions["V___nba_test"]
        self.assertEqual([s["write"][1] for s in (a, b, c)], [1, 2, 1])
        self.assertEqual(b["reads"][0], ("q", 1))
        self.assertNotEqual(a["segment"], c["segment"])
        with self.assertRaises(ValueError):
            analyze(body.replace(" q x\n", " q\n"), "test.cpp", {})
        conditional = body.replace("ops.XOR", "ops.COND")
        self.assertEqual(analyze(conditional, "test.cpp", {}, True), conditional)


def check(compiler):
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        sv = root / "probe.sv"
        sv.write_text("""module probe(input logic clk, input logic [31:0] x, y,
                                    output logic [31:0] q);
            always_ff @(posedge clk)
                q <= (((x ^ (y >> 3)) + (y ^ (x << 4))) & (x | (y << 5)))
                    ^ ((x + (y >> 8)) | (y - (x >> 2)));
        endmodule
        """)
        main = root / "main.cpp"
        main.write_text("""#include "Vprobe.h"
#include <cstdio>
int main() {
    Vprobe m;
    for (unsigned i=0; i<4096; ++i) {
        m.x = (i / 32) * 7919u;
        m.y = (i / 4) * 65537u;
        m.clk = 0; m.eval();
        m.q = 0xdeadbeef;
        m.clk = 1; m.eval();
        std::printf("%u\\n", m.q);
    }
}
""")
        report = generate(compiler, root / "out", ["--exe", str(main), str(sv)], True)
        def run(model):
            subprocess.run(["make", "-s", "-j2", "-f", "Vprobe.mk"], cwd=model, check=True)
            return subprocess.check_output([model / "Vprobe"])
        expected = run(root / "out/base")
        marked = root / "out/marked"
        assert run(marked) == expected
        sites = [s for group in report["functions"].values() for s in group]
        assert len(sites) == 1 and {n for n, _ in sites[0]["reads"]} == {"x", "y"}
        unit = marked / sites[0]["unit"]
        text = unit.read_text()
        assert "k1 != vlSelf->y" in text
        unit.write_text(text.replace("k1 != vlSelf->y", "false"))
        assert run(marked) != expected, "missed invalidation went undetected"
        print("4096 edges matched; dropped y invalidation detected")
        sv.write_text("""module probe(input logic clk, input logic [31:0] x,
                                    output logic [31:0] q);
            always_ff @(posedge clk) begin
                q <= x;
                if (x == 7) $display("observable");
            end
        endmodule
        """)
        empty = generate(compiler, root / "empty", [str(sv)], True)
        assert not empty["applied"] and empty["eligible"] == 0
        assert all(unit["marked"] == unit["output"] for unit in empty["units"].values())


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
