#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Generate OpCopyMemory wave vectors with independently known output bytes."""
import subprocess
import tempfile
from pathlib import Path

import shader_vectors as sv


ASM = """OpCapability Shader
OpMemoryModel Logical GLSL450
OpEntryPoint GLCompute %main "main"
OpExecutionMode %main LocalSize 1 1 1
OpDecorate %block Block
OpMemberDecorate %block 0 Offset 0
OpDecorate %src DescriptorSet 0
OpDecorate %src Binding 0
OpDecorate %dst DescriptorSet 0
OpDecorate %dst Binding 1
%void = OpTypeVoid
%fn = OpTypeFunction %void
%u = OpTypeInt 32 0
%zero = OpConstant %u 0
%vec = OpTypeVector %u 4
%block = OpTypeStruct {ty}
%buf = OpTypePointer StorageBuffer %block
%ptr = OpTypePointer StorageBuffer {ty}
%scratch = OpTypePointer Function {ty}
%src = OpVariable %buf StorageBuffer
%dst = OpVariable %buf StorageBuffer
%main = OpFunction %void None %fn
%entry = OpLabel
%tmp = OpVariable %scratch Function
%a = OpAccessChain %ptr %src %zero
%b = OpAccessChain %ptr %dst %zero
OpCopyMemory %tmp %a
OpCopyMemory %b %tmp{mask}
OpReturn
OpFunctionEnd
"""


def main():
    out = Path(sv.OUT)
    with tempfile.TemporaryDirectory() as tmp:
        sv.OUT = tmp
        for seed, count, mask in ((1, 1, ''), (2, 4, ''), (3, 4, ' Volatile')):
            asm = ASM.format(ty='%u' if count == 1 else '%vec', mask=mask)
            path = Path(tmp) / 'copy.spv'
            subprocess.run(['spirv-as', '--target-env', 'vulkan1.1', '-o', path, '-'],
                           input=asm, text=True, check=True)
            subprocess.run(['spirv-val', '--target-env', 'vulkan1.1', path], check=True)
            words = sv.read_spv(path)
            desc = dict(fmt='u', groups=(1, 1, 1), bindings=[(0, 0, 4, 0), (0, 1, 4, 1)])
            src = [0x12345678, 0x80000001, 0xffffffff, 0x7fc12345]
            dst = [0xa5a5a5a5] * 4
            expected = dst if mask else src[:count] + dst[count:]
            record = sv._build_hexw(words, desc, [src, dst], seed, (0, 0), False)
            robust, _, _, model = sv.model_run(record, desc['bindings'])
            output = [model.mread(model.binds[1][3] + 4*i) for i in range(4)]
            if robust or output != expected or model.fault != ('COPYMEMORY' if mask else None):
                raise ValueError((seed, robust, output, model.fault))
            sv.emit('copymemory', seed, words, desc, [src, dst],
                    oracle_out=None if mask else src + expected, expect_done=2 if mask else 1)
            for suffix in ('hex', 'exp'):
                name = f'copymemory_{seed}.{suffix}'
                (out / name).write_bytes((Path(tmp) / name).read_bytes())


if __name__ == '__main__':
    main()
