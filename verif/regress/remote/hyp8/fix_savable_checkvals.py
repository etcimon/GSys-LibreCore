#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Normalize mismatched __Vdeserialize checkvals to the __Vserialize value.

Verilator's emitSavableImp recomputes the per-module identity hash inside the
serialize/deserialize emission loop. For very large modules the AST stmtsp can
grow between the two emissions (lazy dtype resolution appends vars that the
member loop then skips), so the generated __Vserialize and __Vdeserialize
constants differ and every restore fails with "Can't deserialize save-restore
file as was made from different model" even though the snapshot was written by
the same binary. tools/verilator V3EmitCImp.cpp carries the permanent fix
(compute the hash once); this pass heals models verilated by prebuilt
compilers. It is idempotent and only rewrites the deserialize literal to the
sibling serialize value inside each *__Slow.cpp.

Usage: fix_savable_checkvals.py <verilated-model-dir> [...]
"""
import re
import sys
from pathlib import Path

SER_RE = re.compile(
    r'void (\S+)::__Vserialize\(VerilatedSerialize& os\) \{\s*'
    r'uint64_t __Vcheckval = (0x[0-9a-fA-F]+)')
DE_RE = re.compile(
    r'(void (\S+)::__Vdeserialize\(VerilatedDeserialize& os\) \{\s*'
    r'uint64_t __Vcheckval = )(0x[0-9a-fA-F]+)')


def fix_file(path):
    text = path.read_text(errors='replace')
    ser_vals = {m.group(1): m.group(2) for m in SER_RE.finditer(text)}
    if not ser_vals:
        return 0
    out = []
    last = 0
    changed = 0
    for m in DE_RE.finditer(text):
        want = ser_vals.get(m.group(2))
        if want is None or want == m.group(3):
            continue
        out.append(text[last:m.start(3)])
        out.append(want)
        last = m.end(3)
        changed += 1
        print(f"{path.name}: {m.group(2)} checkval {m.group(3)} -> {want}")
    if not changed:
        return 0
    out.append(text[last:])
    path.write_text(''.join(out))
    return changed


def main():
    total = 0
    for arg in sys.argv[1:]:
        root = Path(arg)
        files = sorted(root.glob('*__Slow.cpp')) if root.is_dir() else [root]
        for path in files:
            if path.suffix == '.cpp':
                total += fix_file(path)
    print(f"fixed {total} savable checkval(s)")
    return 0


if __name__ == '__main__':
    sys.exit(main())
