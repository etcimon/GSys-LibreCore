# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import unittest

from g6lc_repeat_probe import FUNCTION, instrument
from g6lc_repeat_rank import observations, screen


class RepeatProbeTests(unittest.TestCase):
    def test_early_return_and_omitted_members(self):
        source = ("VL_INLINE_OPT void V___nba_comb_0(V* vlSelf) {\n"
                  "    // Body\n    vlSelf->a = vlSelf->b[0];\n}")
        records = {}
        def patch(text):
            return FUNCTION.sub(lambda m: instrument(m, {"V": {"a"}}, records), text)
        early = source.replace("// Body", "// Body\n    if (stop) return;")
        self.assertEqual(patch(early), early)
        patched = patch(source)
        self.assertEqual(records["V___nba_comb_0"]["omitted"], ["b"])
        self.assertIn("vlSelf->a = vlSelf->b[0];", patched)
        self.assertNotIn("sizeof(vlSelf->b)", patched)

    def test_charge_shared_body_once_or_not_at_all(self):
        results = observations(["REPEAT foo 10 10 10", "REPEAT bar 10 8 5"], {"foo", "bar"})
        rows = [(1, "_Z3foov", 80)]
        aliases = {1: ["_Z3foov", "_Z3barv"]}
        fields = {n: dict(omitted=[], indirect=n == "bar") for n in results}
        report = screen(rows, aliases, results, 100, "instructions:u", fields)
        self.assertEqual(report["stable_proxy_pct"], 40)
        self.assertEqual(report["no_known_gap_proxy_pct"], 0)
        self.assertGreater(report["required_fraction"]["30pct_remaining"], 1)
        cycles = screen(rows, aliases, results, 100, "cycles:u", fields)
        self.assertEqual(cycles["required_fraction"]["2x"], 1.25)
        aliases[1].append("_Z3bazv")
        self.assertEqual(screen(rows, aliases, results, 100, "cycles:u", fields)["matched_pct"], 0)
        with self.assertRaises(ValueError):
            observations(["REPEAT foo 10 8 9"], {"foo"})
