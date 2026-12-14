# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import unittest

from g6lc_carry import analyze, exposure, full, route_exposure, runs, transfer, window_mask


def node(op, width, *args, **attrs):
    return dict(op=op, bits=width, inputs=list(enumerate(args)), file="test.sv", line=1, **attrs)


class CarryTests(unittest.TestCase):
    def test_dynamic_window_dependencies(self):
        for bits in (5, 32, 77):
            for count in (0, 1, bits - 1, bits, bits + 1, 2**64):
                for op in ("SHIFTL", "SHIFTR", "SHIFTRS"):
                    for bit in range(bits):
                        src = bit - count if op == "SHIFTL" else bit + count
                        if op == "SHIFTRS":
                            src = min(src, bits - 1)
                        expected = 1 << src if 0 <= src < bits else 0
                        self.assertEqual(window_mask(op, bits, bits, 1 << bit, count), expected)
        self.assertEqual(window_mask("MUX", 77, 32, full(32), 45), full(32) << 45)
        self.assertIsNone(window_mask("MUX", 77, 32, 1, 46))
        graph = {0: node("VARPACKED", 1024), 1: node("VARPACKED", 10),
                 2: node("NOT", 1024, 0), 3: node("MUX", 32, 2, 1)}
        windows = {}
        self.assertEqual(analyze(graph, windows=windows)[2]["omitted_words"], 0)
        self.assertEqual(windows[3]["max_window_words"], 2)
        self.assertTrue(windows[3]["requires_bounds"])

    def test_arithmetic_needs_low_bits_not_just_selected_bits(self):
        for op, fn in (("ADD", int.__add__), ("SUB", int.__sub__), ("MUL", int.__mul__),
                       ("AND", int.__and__), ("OR", int.__or__), ("XOR", int.__xor__)):
            for mask in range(16):
                left, right = transfer(node(op, 4), (4, 4), mask)
                for a in range(16):
                    for b in range(16):
                        self.assertEqual(fn(a, b) & mask, fn(a & left, b & right) & mask)
        self.assertEqual(transfer(node("ADD", 64), (64, 64), 1 << 32), (full(33),) * 2)
        self.assertIsNone(transfer(node("ADD", 64), (63, 64), 3))
        self.assertEqual(transfer(node("EXTENDS", 64), (17,), 1 << 63), (1 << 16,))
        self.assertEqual(list(runs(0b1011101)), [(0, 1), (2, 5), (6, 7)])

    def test_union_mux_and_barriers(self):
        g = {0: node("VARPACKED", 1), 1: node("VARPACKED", 96),
             2: node("NOT", 96, 1), 3: node("COND", 96, 0, 1, 2),
             4: node("SEL", 8, 3, lsb=5), 5: node("SEL", 8, 3, lsb=70)}
        paths = analyze(g)
        self.assertEqual(paths[2]["ranges"], [(5, 13), (70, 78)])
        self.assertEqual(paths[2]["omitted_words"], 1)
        self.assertEqual(analyze(g, 64)[2]["omitted_words"], 0)
        for barrier in ("VARPACKED", "ARRAYSEL", "SHIFTL"):
            g[6] = node(barrier, 96, 3)
            self.assertEqual(analyze(g)[2]["omitted_words"], 0)
        g[6] = node("SEL", 8, 3, lsb=89)
        self.assertEqual(analyze(g)[2]["omitted_words"], 0)
        g[2] = node("NOT", 96, 3)
        with self.assertRaises(ValueError):
            analyze(g)

    def test_boundary_is_not_direct_exposure(self):
        g = {0: node("VARPACKED", 64), 1: node("ADD", 64, 0, 0),
             2: node("SEL", 8, 1, lsb=48), 3: node("SEL", 8, 1, lsb=56),
             4: node("CONCAT", 16, 3, 2), 5: node("NOT", 16, 4)}
        paths = {("a", v): p for v, p in analyze(g).items()}
        self.assertEqual(paths["a", 1]["omitted_words"], 0)
        shared = {(("a", 1, "ADD", 64), ("a", 5, "NOT", 16)): 17}
        self.assertEqual(route_exposure(paths, {}, shared, 20)["periods"], {"other_marked": 17})
        adjacent = route_exposure(paths, {}, shared, 20, boundary=True)
        self.assertEqual(adjacent["periods"], {"contiguous": 17})

    def test_cross_boundary_route_and_multiplicity(self):
        g = {0: node("VARPACKED", 128), 1: node("SEL", 32, 0, lsb=15),
             2: node("SEL", 32, 0, lsb=47), 3: node("CONCAT", 64, 2, 1),
             4: node("SEL", 20, 3, lsb=24)}
        self.assertEqual(analyze(g)[4]["route"]["segments"], [[0, 0, 39, 20]])
        g[2]["lsb"] = 67
        pieces = analyze(g)[4]["route"]["segments"]
        self.assertEqual(pieces, [[0, 0, 39, 8], [8, 0, 67, 12]])
        for i in range(128):
            x = 1 << i
            expected = (((x >> 15) & full(32)) | ((x >> 67) << 32)) >> 24
            self.assertEqual(sum(((x >> lo) & full(n)) << dst for dst, _, lo, n in pieces),
                             expected & full(20))
        g[4] = node("CONCAT", 64, 1, 1)
        self.assertEqual(analyze(g)[4]["route"]["kind"], "broadcast")
        paths = {("a", v): p for v, p in analyze(g).items()}
        ref = lambda v: ("a", v, g[v]["op"], g[v]["bits"])
        single = {ref(1): 10, ref(4): 20, ("b", 1, "SEL", 32): 5}
        shared = {(ref(2), ref(3)): 30}
        view = route_exposure(paths, single, shared, 100)
        self.assertEqual(view["periods"], dict(ambiguous=10, broadcast=20, other_marked=5, strided=30))
        self.assertEqual(sum(exposure(paths, single, shared, 100)["periods"].values()), 65)
