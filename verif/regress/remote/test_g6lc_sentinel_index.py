# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import unittest

from g6lc_sentinel_index import index, ready_frontiers, scenario, schedule_input, serial_moves
from g6lc_sentinel_dataflow import dataflow_index
from g6lc_sentinel_stamps import instrument


class SentinelTest(unittest.TestCase):
    def test_lane_carry_is_a_screen_not_an_index_proof(self):
        storage = dict(external_refs=False, module_refs=True, keep=False, file="pick.sv", line=1)
        vertices = [dict(id=0, op="VARPACKED", bits=8, name="gate", inputs=[], **storage),
                    dict(id=1, op="VARARRAY", name="rows", inputs=[], **storage),
                    dict(id=2, op="CONST", bits=3, inputs=[]),
                    dict(id=3, op="ARRAYSEL", bits=32, inputs=[[0, 1], [1, 2]]),
                    dict(id=4, op="SEL", bits=1, lsb=2, inputs=[[0, 0]])]
        for i in range(32):
            vertices.append(dict(id=5+i, op="SEL", bits=1, lsb=i, inputs=[[0, 3]]))
            vertices.append(dict(id=50+i, op="AND", bits=1, file="pick.sv", line=2,
                                 inputs=[[i % 2, 4], [1-i % 2, 5+i]]))

        def carries():
            raw = dict(module="pick", phase="pre", vertices=vertices)
            return [r for r in dataflow_index(raw)["regions"] if r["operation"] == "lane_carry"]

        region, = carries()
        self.assertEqual((region["vertex"], region["control"]), (50, 0))
        self.assertEqual((region["lane"], region["lane_bits"], region["copies"]), (2, 32, 1))
        self.assertFalse(region["index_proven"])
        self.assertIn("indexed_storage", region["producer_frontier"]["hazards"])
        vertices[-2]["lsb"] = 30
        self.assertFalse(carries())
        vertices[-2]["lsb"] = 31
        vertices[3]["inputs"][1][1] = 0
        self.assertFalse(carries())

    def test_packed_fields_preserve_lanes_duplicates_and_storage(self):
        vertices = [dict(id=0, op="VARPACKED", name="records", inputs=[], bits=160, file="field.sv", line=1,
                         external_refs=False, module_refs=False, keep=True)]
        for i, offset in enumerate([96, 32, 0, 64, 32, 129], 1):
            vertices.append(dict(id=i, op="SEL", bits=16, lsb=offset, inputs=[[0, 0]],
                                 file="field.sv", line=1))
            vertices.append(dict(id=i+10, op="NOT", bits=16, inputs=[[0, i]]))
        raw = dict(module="leaf", phase="post inline", vertices=vertices)
        region, = dataflow_index(raw)["regions"]
        self.assertEqual(region["probe_candidates"], ["field_deinterlace"])
        self.assertEqual((region["first_bit"], region["stride"], region["lanes"]), (0, 32, 4))
        self.assertEqual(region["members"], [3, 2, 5, 4, 1])
        self.assertEqual(region["readers_per_lane"], [1, 2, 1, 1])
        self.assertEqual(region["producer_frontier"]["hazards"], ["observable_storage"])
        vertices[1]["lsb"] = 97
        self.assertEqual(dataflow_index(raw)["regions"], [])

    def test_byte_plane_requires_unshared_lsb_first_tree(self):
        vertices = [dict(id=0, op="VARPACKED", name="row", inputs=[], bits=64, file="plane.sv", line=1,
                         external_refs=False, module_refs=False, keep=False)]
        for i in range(1, 9):
            vertices.append(dict(id=i, op="SEL", bits=1, lsb=8*i-1, inputs=[[0, 0]],
                                 file="plane.sv", line=2))
            if i > 1:
                vertices.append(dict(id=i+10, op="CONCAT", bits=i, file="plane.sv", line=3,
                                     inputs=[[0, i], [1, 1 if i == 2 else i+9]]))
        vertices.append(dict(id=20, op="NOT", bits=8, inputs=[[0, 18]]))
        raw = dict(module="leaf", phase="pre", vertices=vertices)

        def probes():
            return {p for r in dataflow_index(raw)["regions"] for p in r["probe_candidates"]}

        self.assertIn("pack_byte_plane", probes())
        vertices.append(dict(id=21, op="NOT", bits=1, inputs=[[0, 1]]))
        self.assertNotIn("pack_byte_plane", probes())
        self.assertIn("one_word_pext", probes())

    def test_serial_forwarding_and_dependency_mutations(self):
        raw = dict(schema="v3-serial-moves-1", region="act", order=[2, 1, 0], nodes=[
            dict(id=0, domain=1, scope=0, deleted=False, deps=[1]),
            dict(id=1, deps=[2]),
            dict(id=2, domain=0, scope=0, deleted=False, deps=[])])
        result = serial_moves(raw)
        self.assertEqual(result["longest_dependency_chain"], 3)
        self.assertEqual(result["domain_transitions"], 1)
        for order in ([1, 2, 0], [2, 2, 0], [2, 0], [2, True, 0]):
            with self.assertRaises(ValueError):
                serial_moves(dict(raw, order=order))
        del raw["nodes"][0]["scope"]
        with self.assertRaisesRegex(ValueError, "logic vertex"):
            serial_moves(raw)

    def test_stamp_overlay_preserves_waits_and_signals(self):
        raw = dict(schema="v3-sentinel-1", region="nba", tasks=[
            dict(id=1, lane=0, waits=[], deps=[]), dict(id=2, lane=1, waits=[1], deps=[1])])
        source = """void Vleaf____Vthread__nba__0(void* p) {
    Verilated::mtaskId(1);
    Verilated::endOfThreadMTask(q);
    vlSelf->__Vm_mtask_done__nba.signal(1, even_cycle);
}
void Vleaf____Vthread__nba__1(void* p) {
    vlSelf->__Vm_mtask_done__nba.wait(even_cycle, 0x2ULL);
    Verilated::mtaskId(2);
    Verilated::endOfThreadMTask(q);
}
"""
        observed = instrument(source, raw)
        self.assertLess(observed.index("trace.end();"), observed.index(".signal("))
        self.assertLess(observed.index("trace.arrive(2);"), observed.index(".wait("))
        self.assertLess(observed.index(".wait("), observed.rindex("trace.begin();"))
        with self.assertRaisesRegex(ValueError, "wait mask"):
            instrument(source.replace("0x2ULL", "0x4ULL"), raw)
        with self.assertRaisesRegex(ValueError, "task order"):
            instrument(source.replace("mtaskId(2)", "mtaskId(3)"), raw)

    def test_ready_sets_ignore_lane_order_but_keep_hidden_dependencies(self):
        raw = dict(schema="v3-sentinel-1", region="nba", tasks=[
            dict(id=1, lane=0, waits=[], deps=[]), dict(id=2, lane=0, waits=[], deps=[]),
            dict(id=3, lane=0, waits=[], deps=[1]), dict(id=4, lane=1, waits=[3], deps=[3])])
        self.assertEqual(ready_frontiers(raw)["semantic_waves"], [[1, 2], [3], [4]])
        with self.assertRaisesRegex(ValueError, "compiler region"):
            ready_frontiers({"seq": {"0": [1]}, "pred": {"1": []}})
        raw["tasks"].append(dict(id=2, lane=1, waits=[], deps=[]))
        with self.assertRaisesRegex(ValueError, "duplicate"):
            ready_frontiers(raw)

    def test_decode_reuse_requires_more_members_than_binary_keys(self):
        def probes(count):
            vertices = [dict(id=0, op="SEL", bits=2, inputs=[])]
            for i in range(1, count + 1):
                vertices.extend([
                    dict(id=i, op="CONST", bits=2, inputs=[]),
                    dict(id=i+10, op="EQ", bits=1, inputs=[[0, 0], [1, i]], file="x.sv", line=i),
                    dict(id=i+20, op="NOT", bits=1, inputs=[[0, i+10]])])
            group, = dataflow_index(dict(module="test", phase="pre", vertices=vertices))["regions"]
            return group.get("probe_candidates", [])

        self.assertEqual(probes(4), [])
        self.assertEqual(probes(5), ["decode_reuse"])

    def test_control_banks_keep_width_identity_and_exclude_dead_outputs(self):
        def node(i, op, bits, *args):
            return dict(id=i, op=op, bits=bits, file="test.sv", line=i,
                        inputs=list(reversed(list(enumerate(args)))))

        vertices = [node(0, "SEL", 8), node(1, "CONST", 8), node(2, "CONST", 8),
                    node(3, "EQ", 1, 0, 1), node(4, "EQ", 1, 2, 0),
                    node(5, "COND", 8, 3, 0, 1), node(6, "COND", 8, 3, 2, 0),
                    node(7, "COND", 8, 3, 2, 1), node(8, "COND", 8, 4, 2, 1),
                    node(9, "COND", 1, 3, 3, 4), node(10, "OR", 8, 5, 6),
                    node(11, "OR", 8, 8, 10), node(12, "NOT", 1, 9)]
        result = dataflow_index(dict(module="test", phase="pre", vertices=vertices))
        self.assertEqual([(r["operation"], r["source"], r["members"]) for r in result["regions"]],
                         [("shared_decode", 0, [3, 4]), ("shared_guard", 3, [5, 6])])

    def setUp(self):
        # Task 4 waits for 2; half its wait is for preceding work, not 2.
        self.rows = {1: (0, 0, 8), 2: (8, 8, 12), 3: (0, 0, 4), 4: (4, 12, 18)}
        self.schedule = dict(seq={"0": [1, 2], "1": [3, 4]},
                             pred={"1": [], "2": [], "3": [], "4": [2]})

    def test_blocker_and_reorder_gate(self):
        captures = [{1: self.rows}, {2: self.rows}]
        result = index(self.schedule, captures)
        self.assertEqual(result["blockers"], [dict(producers=(2,), consumer=4,
                                                   count=2, body_ns=8, prefix_ns=8)])
        self.assertIn("blocked", result["reorder"]["status"])
        self.schedule["full_pred"] = self.schedule["pred"].copy()
        prediction = index(self.schedule, captures)["reorder"]
        self.assertEqual(prediction["swap"], [1, 2])
        self.assertAlmostEqual(prediction["holdout_gain_pct"], 100 / 3)
        self.schedule["full_pred"]["2"] = [1]
        self.assertNotIn("swap", index(self.schedule, captures)["reorder"])

    def test_hidden_dependency_must_be_ordered(self):
        raw = dict(schema="v3-sentinel-1", tasks=[
            dict(id=1, lane=0, waits=[], deps=[]), dict(id=2, lane=1, waits=[], deps=[1])])
        with self.assertRaisesRegex(ValueError, "uncovered"):
            schedule_input(raw)
        raw["tasks"][1]["lane"] = 0
        self.assertEqual(schedule_input(raw)["full_pred"]["2"], [1])

    def test_incomplete_round(self):
        del self.rows[1]
        with self.assertRaisesRegex(ValueError, "incomplete"):
            index(self.schedule, [{1: self.rows}])

    def test_joint_scenario_keeps_wait_and_lane_overlap(self):
        # Shortening both lanes is not additive. Task 3 already fits
        # beneath 1+2, and halving it doesn't advance the join.
        result = scenario(self.schedule, {1: self.rows}, {1: 0.5, 3: 0.5})
        self.assertEqual(result["measured_span_ns"], 18)
        self.assertEqual(result["projected_span_ns"], 14)
        with self.assertRaises(ValueError):
            scenario(self.schedule, {1: self.rows}, {5: 0.5})

    def test_descending_select_is_not_pext(self):
        def node(i, op, bits, inputs, **extra):
            return dict(id=i, op=op, bits=bits, inputs=inputs, file="leaf.sv", line=3, **extra)

        # The operand numbers, not file order, determine the projection.
        raw = dict(module="leaf", phase="pre", vertices=[
            node(0, "VARPACKED", 16, [], name="row", keep=True,
                 module_refs=True, external_refs=False),
            node(1, "SEL", 1, [[0, 0]], lsb=3), node(2, "SEL", 1, [[0, 0]], lsb=11),
            node(3, "CONCAT", 2, [[1, 2], [0, 1]])])
        result = dataflow_index(raw)
        self.assertEqual(result["regions"][0]["bit_indices"], [11, 3])
        self.assertEqual(result["regions"][0]["probe_candidates"], [])
        frontier = result["regions"][0]["producer_frontier"]
        self.assertEqual(frontier["storage_vertices"], [0])
        self.assertEqual(frontier["hazards"], ["observable_storage"])
        self.assertFalse(frontier["epoch_proven"])
        self.assertEqual(result["storage"][0]["consumers"], 2)
        self.assertTrue(result["storage"][0]["keep"])

    def test_transpose_proof_rejects_wrong_bit_and_extra_reader(self):
        graph = dict(module="t", phase="pre", vertices=[])
        nodes = graph["vertices"]

        def add(op, bits, sources=(), **extra):
            i = len(nodes)
            nodes.append(dict(id=i, op=op, bits=bits, inputs=list(enumerate(sources)),
                              file="t.sv", line=1, **extra))
            return i

        def var(bits, name):
            return add("VARPACKED", bits, name=name, keep=False, module_refs=False,
                       external_refs=False)

        source, tmp, mask = var(64, "rows"), var(64, "cols"), var(8, "mask")
        for col in range(8):
            v = add("SEL", 1, [source], lsb=col)
            for row in range(1, 8):
                v = add("CONCAT", row+1, [add("SEL", 1, [source], lsb=row*8+col), v])
            nodes[tmp]["inputs"].insert(0, [7-col, v, 8*col])
            read = add("SEL", 8, [tmp], lsb=8*col)
            add("REDOR", 1, [add("AND", 8, [mask, read])])

        def matches():
            return [r for r in dataflow_index(graph)["regions"]
                    if r["operation"] == "masked_transpose_reductions"]

        self.assertEqual(len(matches()), 1)
        first = nodes[3]
        first["lsb"] = 1
        self.assertFalse(matches())
        first["lsb"] = 0
        add("SEL", 1, [tmp], lsb=0)
        self.assertFalse(matches())


if __name__ == "__main__":
    unittest.main()
