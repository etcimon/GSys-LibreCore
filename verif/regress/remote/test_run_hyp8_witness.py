# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
import hashlib
import io
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import run_hyp8_witness as witness


class WitnessTimeoutTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='g6lc-witness-timeout-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.runs = self.root / 'runs'
        intout = self.runs / 'hyp8-int' / 'output'
        model = intout / 'model' / 'Variane_testharness'
        model.parent.mkdir(parents=True)
        model.write_bytes(b'model')
        model_sha = hashlib.sha256(b'model').hexdigest()
        (intout / 'results.json').write_text(json.dumps({
            'build': {'modelSha256': model_sha, 'nativeTuning': 'test'}}))
        fwdir = self.runs / 'hyp8-fw' / 'output' / 'firmware'
        fwdir.mkdir(parents=True)
        self.fw = fwdir / 'fw_payload.elf'
        self.fw.write_bytes(b'firmware')
        self.fw_sha = hashlib.sha256(b'firmware').hexdigest()
        self.out = self.root / 'witness-output'
        self.out.mkdir()

    def run_witness(self, **env):
        base_env = {
            'TH_OUT_DIR': str(self.out),
            'HYP8_INT_TAG': 'hyp8-int',
            'HYP8_FW_SHA256': self.fw_sha,
            'HYP8_TOHOST': '0',
            'HYP8_MAX_CYCLES': '800000000',
            'HYP8_PLUSARGS': '+core_notrace +rvfi_notrace',
        }
        base_env.update(env)
        popen = Mock()
        popen.pid = 4321
        with patch.object(witness, 'RUNS', self.runs), \
             patch.dict('os.environ', base_env, clear=True), \
             patch('sys.stdout', new=io.StringIO()), \
             patch.object(witness.subprocess, 'Popen', return_value=popen) as popen_cls:
            self.assertEqual(witness.main(), 0)
        record = json.loads((self.out / 'witness.json').read_text())
        return record, popen_cls.call_args[0][0]

    def test_max_cycles_also_bounds_rvfi_tracer_by_default(self):
        record, argv = self.run_witness()
        self.assertIn('+max-cycles=800000000', argv)
        self.assertIn('+time_out=800000000', argv)
        self.assertEqual(argv.count('+time_out=800000000'), 1)
        self.assertLess(argv.index('+max-cycles=800000000'),
                        argv.index('+time_out=800000000'))
        self.assertEqual(record['timeOut'], '800000000')

    def test_time_out_environment_override_is_emitted(self):
        record, argv = self.run_witness(HYP8_TIME_OUT='100000')
        self.assertIn('+max-cycles=800000000', argv)
        self.assertIn('+time_out=100000', argv)
        self.assertNotIn('+time_out=800000000', argv)
        self.assertEqual(record['timeOut'], '100000')

    def test_explicit_time_out_plusarg_wins_without_duplicate(self):
        record, argv = self.run_witness(
            HYP8_TIME_OUT='900000000',
            HYP8_PLUSARGS='+time_out=123456 +core_notrace')
        self.assertIn('+time_out=123456', argv)
        self.assertNotIn('+time_out=900000000', argv)
        self.assertEqual(len([x for x in argv if x.startswith('+time_out=')]), 1)
        self.assertEqual(record['timeOut'], '123456')


if __name__ == '__main__':
    unittest.main()
