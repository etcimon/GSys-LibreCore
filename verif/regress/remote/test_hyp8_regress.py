#!/usr/bin/env python3
# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Unit tests for verif/regress/remote/hyp8/run_hyp8_regress.py.

Covers registry integrity (unique names, valid fields, referenced
repo files exist), selection/filtering, CLI --list/--dry-run, and the
scoreboard exit-code semantics.  Runs on any host with the repo checkout;
RTL-tree files under build-platform/workspace/hyp are gitignored workspace
material and are only existence-checked when the tree is present.
"""

import importlib.util
import io
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[3]
MODULE_PATH = (REPO_ROOT / "verif" / "regress" / "remote" / "hyp8" /
               "run_hyp8_regress.py")


def _load():
    spec = importlib.util.spec_from_file_location("run_hyp8_regress",
                                                  MODULE_PATH)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


rhr = _load()
REGISTRY = rhr.build_registry(REPO_ROOT)
HYP_TREE = REPO_ROOT / "build-platform/workspace/hyp"
HYP_PRESENT = HYP_TREE.is_dir()


def _repo_rel(path: str) -> Path | None:
    """Map an absolute bench-source path back under the repo root."""
    p = Path(path)
    try:
        return p.relative_to(REPO_ROOT)
    except ValueError:
        return None


class RegistryIntegrityTest(unittest.TestCase):
    def test_unique_names(self):
        names = [s.name for s in REGISTRY]
        self.assertEqual(len(names), len(set(names)),
                         "duplicate bench names in registry")

    def test_valid_fields(self):
        for s in REGISTRY:
            self.assertIn(s.stratum, rhr.STRATA, s.name)
            self.assertIn(s.tier, rhr.TIERS, s.name)
            self.assertIn(s.kind, rhr.KINDS, s.name)
            self.assertIn(s.known_status, rhr.KNOWN_STATUSES, s.name)
            self.assertIsInstance(s.name, str)
            self.assertTrue(s.name, "empty bench name")

    def test_required_fields_per_kind(self):
        for s in REGISTRY:
            if s.kind == "vlt":
                self.assertTrue(s.top, s.name)
                self.assertTrue(s.srcs, s.name)
                self.assertTrue(s.expect, s.name)
            elif s.kind == "flist":
                self.assertTrue(s.top, s.name)
                self.assertTrue(s.tbfile, s.name)
                self.assertTrue(s.flists, s.name)
                self.assertTrue(s.expect, s.name)
            elif s.kind == "bash":
                self.assertTrue(s.cmd, s.name)
            elif s.kind == "skip":
                self.assertIsNotNone(s.known_status, s.name)
                self.assertTrue(s.known_reason, s.name)

    def _check_path(self, path: str, bench: str, tracked_only: bool):
        rel = _repo_rel(path)
        self.assertIsNotNone(rel, f"{bench}: {path} outside repo")
        if tracked_only:
            self.assertTrue((REPO_ROOT / rel).is_file(),
                            f"{bench}: missing {rel}")
        elif HYP_PRESENT:
            self.assertTrue((REPO_ROOT / rel).is_file(),
                            f"{bench}: missing {rel}")

    def test_referenced_files_exist(self):
        """Every src/tbfile/flist/extras/bash-script path must exist on disk.

        Paths under verif/, common/, vendor/, core/ are tracked and always
        checked.  Paths under the gitignored hyp workspace are checked only
        when the workspace tree is present locally.
        """
        hyp_prefix = (REPO_ROOT / "build-platform/workspace/hyp").as_posix()
        checked_hyp = 0
        for s in REGISTRY:
            paths = list(s.srcs) + list(s.extras) + list(s.flists)
            if s.tbfile:
                paths.append(s.tbfile)
            if s.cmd and len(s.cmd) > 1 and s.cmd[0] in ("bash", "python3"):
                paths.append(str(REPO_ROOT / s.cmd[1])
                             if not s.cmd[1].startswith("/")
                             else s.cmd[1])
            for p in paths:
                rel = _repo_rel(p)
                self.assertIsNotNone(rel, f"{s.name}: {p} outside repo")
                exists = (REPO_ROOT / rel).exists()
                if Path(p).as_posix().startswith(hyp_prefix):
                    if HYP_PRESENT:
                        checked_hyp += 1
                        self.assertTrue(exists,
                                        f"{s.name}: missing {rel}")
                else:
                    self.assertTrue(exists, f"{s.name}: missing {rel}")
        if HYP_PRESENT:
            self.assertGreater(checked_hyp, 500,
                               "hyp-tree path coverage unexpectedly low")

    def test_tier0_covers_every_stratum(self):
        t0 = rhr.select_benches(REGISTRY, tier="0")
        strata = {s.stratum for s in t0}
        for needed in ("core", "l2", "uncore", "net", "can", "storamic",
                       "ai_island"):
            self.assertIn(needed, strata,
                          f"tier 0 has no {needed} bench")
        self.assertGreaterEqual(len(t0), 12)
        self.assertLessEqual(len(t0), 18)

    def test_lf_issue_public_flat_rw(self):
        """lf_issue's cycle-exact LSU pulse checks require the same
        --public-flat-rw flag the verified leaf script carries."""
        by_name = {s.name: s for s in REGISTRY}
        self.assertIn("--public-flat-rw",
                      by_name["lf_issue"].extra_flags)

    def test_flist_extras_ordering(self):
        """ctrl_* mutant/helper files must be late_extras (they import
        g6lc_core_pkg from inside Flist.g6lc_hyp8); stor_* package files
        must be prepend extras (the flist imports them)."""
        by_name = {s.name: s for s in REGISTRY}
        csr = by_name["vf_ctrl_csr"]
        self.assertTrue(any("mut_commit_stage_delayed" in p
                            for p in csr.late_extras), csr.late_extras)
        self.assertFalse(csr.extras)
        issue = by_name["vf_ctrl_issue"]
        self.assertTrue(any("mut_iq_payload_comb" in p
                            for p in issue.late_extras))
        stor = by_name["vf_stor_ckpt_ctrl"]
        self.assertTrue(any("config_pkg" in p for p in stor.extras))
        self.assertFalse(stor.late_extras)

    def test_known_status_annotations(self):
        by_name = {s.name: s for s in REGISTRY}
        self.assertEqual(by_name["vv_pf_hint"].known_status,
                         "EXPECTED-OFF")
        for n in ("vv_net_native_regs", "vv_pcie_coding",
                  "vv_usb_usb2_pkt_loopback"):
            self.assertEqual(by_name[n].known_status, "PROD-IDENTICAL", n)
        for n in ("bb_skip_hdmi_tmds", "bb_skip_hdmi_scanout",
                  "bb_skip_hdmi_display_top"):
            self.assertEqual(by_name[n].known_status, "NO-HYP-TREE", n)
        for n in ("lf_mshr", "lf_pmp_write", "vf_ctrl_pmp_write",
                  "vf_stor_route"):
            self.assertEqual(by_name[n].known_status, "TB-STALE", n)


class FilteringTest(unittest.TestCase):
    def test_tier_filter(self):
        t0 = rhr.select_benches(REGISTRY, tier="0")
        self.assertTrue(all(s.tier == 0 for s in t0))
        tall = rhr.select_benches(REGISTRY, tier="all",
                                  include_known=True)
        self.assertEqual(len(tall), len(REGISTRY))

    def test_stratum_filter(self):
        sel = rhr.select_benches(REGISTRY, tier="all",
                                 strata=["l2", "uncore"])
        self.assertTrue(sel)
        self.assertTrue(all(s.stratum in ("l2", "uncore") for s in sel))
        names = {s.name for s in sel}
        self.assertIn("vv_l2_hitprot", names)
        self.assertIn("bb_unc_axi_write_combiner", names)
        self.assertNotIn("vv_net_crc", names)

    def test_bench_regex(self):
        sel = rhr.select_benches(REGISTRY, tier="all",
                                 bench_re=r"^vf_ctrl_(lbuf|realign|linecheck)$")
        self.assertEqual({s.name for s in sel},
                         {"vf_ctrl_lbuf", "vf_ctrl_realign",
                          "vf_ctrl_linecheck"})

    def test_known_issues_excluded_by_default(self):
        sel = rhr.select_benches(REGISTRY, tier="all")
        self.assertFalse(any(s.known_status for s in sel))
        sel2 = rhr.select_benches(REGISTRY, tier="all",
                                  include_known=True)
        self.assertTrue(any(s.known_status for s in sel2))
        self.assertEqual(len(sel2), len(REGISTRY))


class CliTest(unittest.TestCase):
    def _run_main(self, argv):
        buf = io.StringIO()
        with redirect_stdout(buf):
            rc = rhr.main(argv)
        return rc, buf.getvalue()

    def test_list_exit_zero(self):
        rc, out = self._run_main(["--list", "--tier", "0"])
        self.assertEqual(rc, 0)
        self.assertIn("vv_l2_hitprot", out)
        self.assertIn("selected", out)

    def test_dry_run_exit_zero(self):
        rc, out = self._run_main(["--dry-run", "--tier", "0",
                                  "--stratum", "core"])
        self.assertEqual(rc, 0)
        self.assertIn("vv_lsq_zicclsm", out)
        self.assertNotIn("vv_net_crc", out)

    def test_empty_selection_exit_two(self):
        rc, _ = self._run_main(["--dry-run", "--bench", "zzz_no_match"])
        # dry-run prints "0 bench(es) selected" and still exits 0
        self.assertEqual(rc, 0)
        rc2, _ = self._run_main(["--bench", "zzz_no_match",
                                 "--mode", "local"])
        self.assertEqual(rc2, 2)


class ScoreboardTest(unittest.TestCase):
    def _rec(self, bench, verdict, known=None):
        return {"bench": bench, "stratum": "core", "tier": 0, "kind": "vlt",
                "known_status": known, "verdict": verdict,
                "wall_s": 1.0, "note": ""}

    def test_unexpected_fail_exit_one(self):
        results = [self._rec("a", "PASS"), self._rec("b", "FAIL")]
        self.assertEqual(rhr.unexpected_failures(results)[0]["bench"], "b")
        summary = rhr.summarize(results)
        self.assertEqual(summary["unexpected_failures"], ["b"])

    def test_known_fail_is_expected(self):
        results = [self._rec("a", "PASS"),
                   self._rec("b", "FAIL", known="PROD-IDENTICAL"),
                   self._rec("c", "SKIP-TB", known="TB-STALE"),
                   self._rec("d", "BUILD-FAIL", known="TB-STALE")]
        self.assertEqual(rhr.unexpected_failures(results), [])
        self.assertEqual(rhr.summarize(results)["unexpected_failures"], [])

    def test_build_fail_unexpected(self):
        results = [self._rec("a", "BUILD-FAIL")]
        self.assertEqual(len(rhr.unexpected_failures(results)), 1)

    def test_json_payload_shape(self):
        with tempfile.TemporaryDirectory() as td:
            out = Path(td) / "v.json"
            results = [self._rec("a", "PASS")]
            payload = {"tag": "t", "summary": rhr.summarize(results),
                       "results": results}
            out.write_text(__import__("json").dumps(payload))
            import json
            back = json.loads(out.read_text())
            self.assertEqual(back["results"][0]["bench"], "a")
            self.assertEqual(back["summary"]["total"], 1)


class EngineHelpersTest(unittest.TestCase):
    def test_expand_flist_core(self):
        srcs, incs, defs = rhr._expand_flist(
            str(REPO_ROOT / "build-platform/workspace/hyp/"
                "hyp_redesign_core_8fo4/core/Flist.g6lc_hyp8"),
            {"${HYP_CORE_DIR}": str(REPO_ROOT / "build-platform/workspace/hyp/"
                                    "hyp_redesign_core_8fo4"),
             "${HYP_APU_DIR}": str(REPO_ROOT / "build-platform/workspace/hyp/"
                                    "hyp_redesign_corev_apu_8fo4"),
             "${HYP_STORAMIC_DIR}": str(REPO_ROOT / "build-platform/workspace/"
                                         "hyp/hyp_redesign_storamic_8fo4"),
             "__repo__": str(REPO_ROOT)})
        self.assertGreater(len(srcs), 100)
        self.assertTrue(any("config_pkg" in s for s in srcs))
        self.assertTrue(any(d == "-DG6LC_FETCH_B" for d in defs))
        if HYP_PRESENT:
            missing = [s for s in srcs if not Path(s).is_file()]
            self.assertEqual(missing, [])

    def test_sim_verdict_pass_and_fail(self):
        spec = rhr.BenchSpec(name="x", stratum="core", tier=0, kind="vlt",
                             top="tb_x", expect="X_PASS")
        v, _ = rhr._sim_verdict(spec, 0, "noise\nX_PASS done")
        self.assertEqual(v, "PASS")
        v, _ = rhr._sim_verdict(spec, 1, "X_PASS done")
        self.assertEqual(v, "FAIL")
        v, _ = rhr._sim_verdict(spec, 0, "nothing")
        self.assertEqual(v, "FAIL")
        v, _ = rhr._sim_verdict(spec, 124, "")
        self.assertEqual(v, "FAIL")

    def test_sim_verdict_mutant(self):
        spec = rhr.BenchSpec(name="m", stratum="core", tier=1, kind="vlt",
                             top="tb_x", expect="FAIL S1_TOKEN",
                             mutant=True)
        v, note = rhr._sim_verdict(spec, 1, "FAIL S1_TOKEN seen")
        self.assertEqual(v, "PASS")
        self.assertIn("mutant killed", note)
        v, _ = rhr._sim_verdict(spec, 0, "FAIL S1_TOKEN seen")
        self.assertEqual(v, "FAIL")
        v, _ = rhr._sim_verdict(spec, 0, "all good")
        self.assertEqual(v, "FAIL")

    def test_ai_scoreboard(self):
        prefix = ("===== bench_a\n  -> PASS (rc=0)\n"
                  "================ SUITE SUMMARY ================\n"
                  "VERDICT      NAME\nPASS         bench_a (resumed)\n")
        good = (prefix + "PASS-XERR    dram_class2\n"
                "PASS=1 FAIL=0 SKIP=0 BUILD-FAIL=0 PASS-XERR=1\n")
        self.assertEqual(rhr._ai_scoreboard(good, 0)[0], "PASS")
        self.assertEqual(rhr._ai_scoreboard(good, 124)[0], "FAIL")
        self.assertEqual(rhr._ai_scoreboard(prefix, 0)[0], "BUILD-FAIL")
        self.assertEqual(rhr._ai_scoreboard(good.replace("PASS=1", "PASS=2"), 0)[0],
                         "BUILD-FAIL")
        skipped = prefix + "SKIP         lrsc\nPASS=1 FAIL=0 SKIP=1 BUILD-FAIL=0 PASS-XERR=0\n"
        for rc in (0, 4):
            self.assertEqual(rhr._ai_scoreboard(skipped, rc)[0], "SKIP-TB")
        failed = (prefix + "BUILD-FAIL   gemm_concurrent\n"
                  "PASS=1 FAIL=0 SKIP=0 BUILD-FAIL=1 PASS-XERR=0\n")
        verdict, note = rhr._ai_scoreboard(failed, 0)
        self.assertEqual(verdict, "FAIL")
        self.assertIn("gemm_concurrent", note)


if __name__ == "__main__":
    unittest.main()
