#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Regenerate the signed narrow wave corpus from validated SPIR-V and Rust."""
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

import sg_reduce_spv as sg
import shader_vectors as sv


def main(oracle):
    out = Path(sv.OUT)
    cases = []
    modules = {}
    for name, family, op, *selector in sg.NARROW_MODULES + sg.NARROW_PERM_MODULES:
        words = (sg.build_perm_narrow(family, op, *selector) if selector
                 else sg.build_narrow(family, op))
        binary = struct.pack(f'<{len(words)}I', *words)
        subprocess.run(['spirv-val', '--target-env', 'vulkan1.2', '-'],
                       input=binary, check=True)
        modules[name] = binary
        desc = sv.DESC[name]
        for seed in sv.SEEDS:
            cases.append((name, seed, words, desc, sv.gen_inputs(desc, seed)))
    request = ''.join(name + ' ' + ' '.join(map(str, inputs[0])) + '\n'
                      for name, _, _, _, inputs in cases)
    response = subprocess.run([oracle], input=request, text=True, check=True,
                              stdout=subprocess.PIPE).stdout.splitlines()
    with tempfile.TemporaryDirectory() as tmp:
        sv.OUT = tmp
        try:
            for (name, seed, words, desc, inputs), line in zip(cases, response, strict=True):
                expected = list(map(int, line.split()))
                record = sv._build_hexw(words, desc, inputs, seed, (0, 0), False)
                result = sv.model_run(record, desc['bindings'])
                robust, actual, _, model = result
                if model.fault or robust or actual != expected:
                    raise ValueError((name, seed, model.fault, robust, actual, expected))
                sv.emit(name, seed, words, desc, inputs, oracle_out=inputs[0] + expected,
                        model_cache=result)
        finally:
            sv.OUT = str(out)
        for name, binary in modules.items():
            (Path(sv.CORPUS) / (name + '.spv')).write_bytes(binary)
        for suffix in ('hex', 'exp'):
            for path in Path(tmp).glob('*.' + suffix):
                (out / path.name).write_bytes(path.read_bytes())
    print(f'{len(modules)} validated modules, {len(cases)} Rust/model matches')


if __name__ == '__main__':
    main(sys.argv[1])
