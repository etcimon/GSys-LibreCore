# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import unittest

from run_ifpf_bench import grade_model


class BenchVerdict(unittest.TestCase):
    def test_peer_failure_dominates_primary_exit(self):
        for code in (126, 127):
            log = (f'*** FAILED *** (tohost = {code}) after 754265 cycles\n'
                   '*** [mc_verdict] program exit code 0\n')
            self.assertEqual(grade_model(log, code, False)['state'], 'peer_anomaly')
        success = '*** SUCCESS *** (tohost = 0) after 78 cycles\n'
        self.assertEqual(grade_model(success, 0, False)['state'], 'pass')
        late = success + '*** [mc_verdict] FAIL: a core ran and then stopped retiring (exit code 126)\n'
        self.assertEqual(grade_model(late, 0, False)['state'], 'peer_anomaly')

    def test_held_overlay_requires_explicit_evidence(self):
        banner = '*** FAILED *** (tohost = 125) after 96 cycles\n'
        prog = '*** [mc_verdict] program exit code 0\n'
        held = '*** [mc_verdict] HELD: still clock-held (exit code 125)\n'
        self.assertEqual(grade_model(banner + prog, 125, False)['state'], 'fail')
        result = grade_model(banner + held + prog, 250, False)
        self.assertEqual((result['state'], result['cycles'], result['tohostVal']), ('pass', 96, '125'))
        self.assertEqual(grade_model(banner + held + prog.replace('code 0', 'code 2'), 125, False)['state'], 'fail')

    def test_noncompletions_are_not_passes(self):
        success = '*** SUCCESS *** (tohost = 0) after 600000 cycles'
        for text, rc, expected in [
                (success + ' [cycle budget reached: no tohost verdict]', 120, 'incomplete'),
                ('*** FAILED *** (tohost = 2) after 30 cycles', 2, 'fail'),
                ('*** [mc_verdict] program exit code 0', 0, 'incomplete'),
                (success + '\n%Error: assertion failed', 0, 'fail'),
                (success, -9, 'fail')]:
            self.assertEqual(grade_model(text, rc, False)['state'], expected)
        self.assertEqual(grade_model(success, 124, True)['state'], 'timeout')
