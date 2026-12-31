# Copyright (c) 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Generated dependency receipts, without invoking a simulator."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from run_hyp8_integration import build_status, digest, model_identity
from run_hyp8_witness import verify_tohost


class IntegrationIdentity(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.compiler = self.root / 'verilator_bin'
        self.compiler.write_bytes(b'corrected')
        self.header = self.root / 'verilated_funcs.h'
        self.header.write_bytes(b'runtime')
        self.pins = digest(self.compiler), self.header, digest(self.header)
        self.metadata = self.root / 'Vg6lc_testharness__verFiles.dat'
        self.entry = f'S  9 0 0 0 0 0 "{self.compiler.as_posix()}"\n'
        self.metadata.write_text(self.entry)
        self.dep = self.root / 'model.d'
        self.dep.write_text(f'model.o: \\\n {self.header}\n')

    def status(self, stage='full'):
        return build_status(dict(model_identity(self.root, *self.pins), rc=0,
                                 simPgoStage=stage, modelSha256='model'))

    def test_compiler_replacement(self):
        self.assertEqual(self.status(), 'build_complete')
        self.compiler.write_bytes(b'stock')
        self.assertEqual(self.status(), 'build_identity_mismatch')

    def test_generated_only_still_requires_one_compiler(self):
        self.dep.unlink()
        self.assertEqual(self.status(), 'build_identity_mismatch')
        self.assertEqual(self.status('verilate'), 'verilated')
        for text in ('', self.entry * 2):
            self.metadata.write_text(text)
            self.assertEqual(self.status('verilate'), 'build_identity_mismatch')

    def test_mixed_runtime_and_prefix_collision(self):
        for other in (f'{self.header} /other/verilated_funcs.h', f'{self.header}.old'):
            self.dep.write_text(f'model.o: {other}\n')
            self.assertEqual(self.status(), 'build_identity_mismatch')

    def test_changed_runtime(self):
        self.header.write_bytes(b'changed')
        self.assertEqual(self.status(), 'build_identity_mismatch')


class FirmwareIdentity(unittest.TestCase):
    @patch('run_hyp8_witness.subprocess.run')
    def test_unique_symbol_and_launch_address(self, nm):
        symbol = '0000000080041730 D tohost\n'
        nm.return_value.stdout = symbol
        self.assertEqual(verify_tohost('fw.elf', '80041730', []), '0x80041730')
        with self.assertRaises(ValueError):
            verify_tohost('fw.elf', '0', [])
        nm.return_value.stdout = '80000000 T _start\n'
        self.assertEqual(verify_tohost('fw.elf', '0', []), '0')
        for output, extra in [('', []), (symbol * 2, []), ('80001000 D tohost', []),
                              (symbol, ['+tohost_addr=0x80001000'])]:
            nm.return_value.stdout = output
            with self.assertRaises(ValueError):
                verify_tohost('fw.elf', '0x80041730', extra)
