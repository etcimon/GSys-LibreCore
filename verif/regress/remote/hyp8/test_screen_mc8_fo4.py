# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import screen_mc8_fo4 as screen


class TimingEvidence(unittest.TestCase):
    def test_tag_does_not_waive_threshold_or_include_test_harness(self):
        files = ["core/serdiv.sv", "tb/g6lc_testharness.sv", "apu/venus.sv",
                 "apu/other.sv", "ai_island/g6lc_ai_pmu_rate.sv"]
        files.extend(f"{d}/unit_{d}.sv" for d in
                     ("net", "usb", "can", "pcie", "storamic", "l2_cache", "l3_cache"))
        modules = [{"id": i, "name": Path(f).stem, "file": f} for i, f in enumerate(files)]
        paths = [{"module_id": i, "path_id": i, "multi_cycle": i < 2,
                  "total_fo4": 20.0 if i < 2 else 19.99} for i in range(len(files))]
        board = {"modules": modules, "paths": paths, "cross_module_paths": []}
        with patch.object(screen, "venus_entries", return_value=["apu/venus.sv"]):
            groups, info = screen.report(board)
        expected = [(20.0, "serdiv", 0)]
        self.assertEqual(groups["synthesizable_all"]["at_least_20"], expected)
        self.assertEqual(info["synthesizable_tagged"]["at_least_20"], expected)
        self.assertEqual(info["synthesizable_untagged"]["at_least_20"], [])
        self.assertEqual(info["excluded_test_only"]["paths"], 1)

    def test_nested_and_shadowed_dependencies(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            inc = root / "inc"
            inc.mkdir()
            source = root / "top.sv"
            source.write_text('`include "leaf.sv"\n')
            (inc / "leaf.sv").write_text('`include "defs.svh"\n')
            header = inc / "defs.svh"
            header.write_text('`include "leaf.sv"\n')
            with patch.object(screen, "ROOT", root):
                def snapshot():
                    return screen.include_hashes([source], ["-I" + str(inc)])

                before = snapshot()
                self.assertEqual(set(before), {"inc/leaf.sv", "inc/defs.svh"})
                header.write_text("`define DEPTH 4\n")
                after = snapshot()
                self.assertNotEqual(before, after)
                (root / "leaf.sv").write_text("module leaf; endmodule\n")
                self.assertNotEqual(after, snapshot())

    def test_matching_count_does_not_hide_a_missing_input(self):
        paths = [Path("a.sv"), Path("b.sv")]
        entries = [{"path": str(p), "parse_ok": True} for p in paths]
        board = {"files": entries, "skipped_files": []}
        screen.check_files(board, paths)
        entries[1]["parse_ok"] = False
        with self.assertRaises(ValueError):
            screen.check_files(board, paths)
        entries[1] = entries[0]
        with self.assertRaises(ValueError):
            screen.check_files(board, paths)

    def test_included_hart_decoder_is_not_a_test_observer(self):
        module = {"name": "g6lc_apu_xbar_hart", "file": "tb/g6lc_testharness.sv"}
        self.assertFalse(screen.is_test_only_module(module))
        self.assertTrue(screen.is_config_selectable_module(module))
        module["name"] = "g6lc_testharness"
        self.assertTrue(screen.is_test_only_module(module))
