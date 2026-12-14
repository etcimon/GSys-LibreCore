# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import unittest

from apu_replay_pair import compare
from apu_replay_transfer import judge


class PairTests(unittest.TestCase):
    def test_transfer_rejects_drift_and_one_order_regression(self):
        def record(order, cycles):
            work = {'pass': dict(cases=2, checks=100, cycles=cycles)}
            return dict(order=order, cpu=2, session='copy', binaries={'A': 'a', 'B': 'b'},
                        sha256={'a': '1', 'b': '2'}, warm_directory=False,
                        runs=[dict(arm=a, work=work, wall_ns=n, instructions=n, host_cycles=n)
                              for a in order for n in [100 if a == 'A' else 80]])
        first, reverse = record('ABBA', 50), record('BAAB', 50)
        self.assertTrue(judge(first, reverse)['prediction_supported'])
        reverse['runs'][0]['instructions'] = 101
        self.assertFalse(judge(first, reverse)['prediction_supported'])
        with self.assertRaisesRegex(ValueError, 'work changed'):
            judge(first, record('BAAB', 49))
        with self.assertRaisesRegex(ValueError, 'fixed binary roles'):
            judge(first, first)
        reverse['sha256']['a'] = '3'
        with self.assertRaisesRegex(ValueError, 'sha256'):
            judge(first, reverse)

    def test_balanced_pair_requires_both_orders(self):
        work = {'pass': dict(cases=2, checks=100, cycles=50)}
        rows = [dict(arm=arm, work=work, wall_ns=n, instructions=n, host_cycles=n)
                for arm, n in zip('ABBA', (100, 80, 80, 100))]
        with self.assertRaisesRegex(ValueError, 'incomplete'):
            compare(rows[:2], False)
        self.assertEqual(compare(rows, False)['decision'], 'candidate for replication')
        reversed_order = [rows[i] for i in (1, 0, 3, 2)]
        self.assertEqual(compare(rows, False), compare(reversed_order, False))
        rows[2]['wall_ns'] = 101
        self.assertEqual(compare(rows, False)['decision'], 'no consistent gain')
        self.assertEqual(compare(reversed_order, False)['decision'], 'no consistent gain')

    def test_wall_gain_is_not_host_throughput(self):
        rows = []
        for arm in 'ABBA':
            cycles = 100 if arm == 'A' else 10
            work = {'pass': dict(cases=2, checks=100, cycles=cycles),
                    'pass_compute': dict(g1=16, g2=16, ulp1=0, ulp2=0, maxulp=0)}
            rows.append(dict(arm=arm, work=work, wall_ns=cycles, instructions=cycles, host_cycles=cycles))
        result = compare(rows, True)
        self.assertEqual(result['wall_ratio'], 10)
        self.assertEqual(result['host_throughput_ratio'], 1)
        self.assertEqual(result['rates']['A'], result['rates']['B'])
        self.assertEqual(result['decision'], 'startup comparison only')
        with self.assertRaisesRegex(ValueError, 'cycle change'):
            compare(rows, False)
        rows[1]['work']['event_sha256'] = 'different-order'
        with self.assertRaisesRegex(ValueError, 'sequence changed'):
            compare(rows, True)
        del rows[1]['work']['event_sha256']
        rows[2]['work']['pass_compute']['maxulp'] = 1
        with self.assertRaisesRegex(ValueError, 'maxulp'):
            compare(rows, True)
