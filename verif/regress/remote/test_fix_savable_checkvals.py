#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""fix_savable_checkvals rewrites only mismatched __Vdeserialize checkvals."""
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / 'hyp8'))
from fix_savable_checkvals import fix_file  # noqa: E402


def slow_cpp(ser, de):
    return f"""void Vtop_a::__Vserialize(VerilatedSerialize& os) {{
    uint64_t __Vcheckval = {ser}ULL;
    os << __Vcheckval;
}}
void Vtop_a::__Vdeserialize(VerilatedDeserialize& os) {{
    uint64_t __Vcheckval = {de}ULL;
    os.readAssert(__Vcheckval);
}}
void Vtop_b::__Vserialize(VerilatedSerialize& os) {{
    uint64_t __Vcheckval = 0x11ULL;
    os << __Vcheckval;
}}
void Vtop_b::__Vdeserialize(VerilatedDeserialize& os) {{
    uint64_t __Vcheckval = 0x11ULL;
    os.readAssert(__Vcheckval);
}}
"""


class FixCheckvalsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'Vtop__Slow.cpp'

    def test_rewrites_only_mismatch(self):
        self.path.write_text(slow_cpp('0xaaaa', '0xbbbb'))
        self.assertEqual(fix_file(self.path), 1)
        text = self.path.read_text()
        self.assertIn('0xaaaaULL;\n    os.readAssert', text)
        self.assertNotIn('0xbbbb', text)
        # matching pair untouched
        self.assertEqual(text.count('0x11ULL'), 2)

    def test_idempotent(self):
        self.path.write_text(slow_cpp('0xaaaa', '0xbbbb'))
        fix_file(self.path)
        self.assertEqual(fix_file(self.path), 0)

    def test_no_serialize_pair_untouched(self):
        self.path.write_text('void Vtop_c::__Vdeserialize(VerilatedDeserialize& os) {\n'
                             '    uint64_t __Vcheckval = 0x22ULL;\n'
                             '    os.readAssert(__Vcheckval);\n}\n')
        self.assertEqual(fix_file(self.path), 0)
        self.assertIn('0x22ULL', self.path.read_text())


if __name__ == '__main__':
    unittest.main()
