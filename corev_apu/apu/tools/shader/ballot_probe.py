#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Assemble subgroup dispatches and compare each SSBO word with Rust."""
import subprocess
import sys
import tempfile
from pathlib import Path

import shader_vectors as sv


ASM = """OpCapability Shader
OpCapability GroupNonUniform
{capabilities}
OpMemoryModel Logical GLSL450
OpEntryPoint GLCompute %main "main" %index %src %dst
OpExecutionMode %main LocalSize {lanes} 1 1
OpDecorate %index BuiltIn LocalInvocationIndex
OpDecorate %array ArrayStride 4
OpDecorate %block Block
OpMemberDecorate %block 0 Offset 0
OpDecorate %src DescriptorSet 0
OpDecorate %src Binding 0
OpDecorate %dst DescriptorSet 0
OpDecorate %dst Binding 1
%void = OpTypeVoid
%fn = OpTypeFunction %void
%bool = OpTypeBool
%u = OpTypeInt 32 0
%vec = OpTypeVector %u 4
%pair = OpTypeVector %u 2
%array = OpTypeRuntimeArray %u
%block = OpTypeStruct %array
%buf = OpTypePointer StorageBuffer %block
%ptr = OpTypePointer StorageBuffer %u
%input = OpTypePointer Input %u
%src = OpVariable %buf StorageBuffer
%dst = OpVariable %buf StorageBuffer
%index = OpVariable %input Input
%zero = OpConstant %u 0
%one = OpConstant %u 1
%two = OpConstant %u 2
%scope = OpConstant %u 3
{constants}
%main = OpFunction %void None %fn
%entry = OpLabel
%id = OpLoad %u %index
%p = OpAccessChain %ptr %src %zero %id
%x = OpLoad %u %p
%pred = OpINotEqual %bool %x %zero
{operations}
{stores}
OpReturn
OpFunctionEnd
"""

BALLOT = """
%xy = OpCompositeConstruct %pair %zero %x
%b0 = OpGroupNonUniformElect %bool %scope
%b1 = OpGroupNonUniformAll %bool %scope %pred
%b2 = OpGroupNonUniformAny %bool %scope %pred
%b3 = OpGroupNonUniformAllEqual %bool %scope %xy
%m = OpGroupNonUniformBallot %vec %scope %pred
%v4 = OpCompositeExtract %u %m 0
%b5 = OpGroupNonUniformInverseBallot %bool %scope %m
%b6 = OpGroupNonUniformBallotBitExtract %bool %scope %m %two
%v7 = OpGroupNonUniformBallotBitCount %u %scope Reduce %m
%v8 = OpGroupNonUniformBallotBitCount %u %scope InclusiveScan %m
%v9 = OpGroupNonUniformBallotBitCount %u %scope ExclusiveScan %m
%v10 = OpGroupNonUniformBallotFindLSB %u %scope %m
%v11 = OpGroupNonUniformBallotFindMSB %u %scope %m
%v12 = OpCompositeExtract %u %m 3
"""

SCAN = """
%v0 = OpGroupNonUniformIAdd %u %scope ClusteredReduce %x %one
%v1 = OpGroupNonUniformIAdd %u %scope ClusteredReduce %x %two
%v2 = OpGroupNonUniformIAdd %u %scope ClusteredReduce %x %four
%v3 = OpGroupNonUniformIAdd %u %scope ClusteredReduce %x %eight
%v4 = OpGroupNonUniformBitwiseAnd %u %scope ExclusiveScan %x
%v5 = OpGroupNonUniformBitwiseOr %u %scope InclusiveScan %x
%v6 = OpGroupNonUniformBitwiseXor %u %scope ClusteredReduce %x %four
%b7 = OpGroupNonUniformLogicalAnd %bool %scope ExclusiveScan %pred
%b8 = OpGroupNonUniformLogicalOr %bool %scope InclusiveScan %pred
%b9 = OpGroupNonUniformLogicalXor %bool %scope Reduce %pred
%fx = OpConvertUToF %float %x
%f10 = OpGroupNonUniformFAdd %float %scope InclusiveScan %fx
%f11 = OpGroupNonUniformFAdd %float %scope ExclusiveScan %fx
%f12 = OpGroupNonUniformFMax %float %scope ClusteredReduce %fx %two
%v10 = OpBitcast %u %f10
%v11 = OpBitcast %u %f11
%v12 = OpBitcast %u %f12
"""


QUAD = """
%v0 = OpGroupNonUniformQuadBroadcast %u %scope %x %zero
%v1 = OpGroupNonUniformQuadBroadcast %u %scope %x %one
%v2 = OpGroupNonUniformQuadBroadcast %u %scope %x %two
%v3 = OpGroupNonUniformQuadBroadcast %u %scope %x %scope
%v4 = OpGroupNonUniformQuadSwap %u %scope %x %zero
%v5 = OpGroupNonUniformQuadSwap %u %scope %x %one
%v6 = OpGroupNonUniformQuadSwap %u %scope %x %two
%v7 = OpGroupNonUniformRotateKHR %u %scope %x %delta %one
%v8 = OpGroupNonUniformRotateKHR %u %scope %x %delta %two
%v9 = OpGroupNonUniformRotateKHR %u %scope %x %delta %four
%v10 = OpGroupNonUniformRotateKHR %u %scope %x %delta %eight
%b11 = OpGroupNonUniformQuadAllKHR %bool %pred
%b12 = OpGroupNonUniformQuadAnyKHR %bool %pred
"""


LOOP = """
OpBranch %header
%header = OpLabel
%iteration = OpPhi %u %zero %entry %next %continue
%more = OpULessThan %bool %iteration %scope
OpLoopMerge %exit %continue None
OpBranchConditional %more %body %exit
%body = OpLabel
%bit = OpShiftLeftLogical %u %one %iteration
%selected = OpBitwiseAnd %u %x %bit
%active = OpINotEqual %bool %selected %zero
OpSelectionMerge %join None
OpBranchConditional %active %participate %join
%participate = OpLabel
%value = OpIAdd %u %id %bit
%sum = OpGroupNonUniformIAdd %u %scope Reduce %value
%mask = OpGroupNonUniformBallot %vec %scope %active
%low = OpCompositeExtract %u %mask 0
%upper = OpShiftLeftLogical %u %sum %eight
%packed = OpBitwiseOr %u %upper %low
OpBranch %join
%join = OpLabel
%result = OpPhi %u %packed %participate %zero %body
%base = OpIMul %u %iteration %eight
%offset = OpIAdd %u %base %id
%out = OpAccessChain %ptr %dst %zero %offset
OpStore %out %result
OpBranch %continue
%continue = OpLabel
%next = OpIAdd %u %iteration %one
OpBranch %header
%exit = OpLabel
"""


def module(lanes, name):
    constants, stores = [], []
    if name == 'sg_loop':
        return ASM.format(lanes=lanes, constants='%eight = OpConstant %u 8',
                          capabilities='OpCapability GroupNonUniformArithmetic\n'
                                       'OpCapability GroupNonUniformBallot',
                          operations=LOOP, stores='')
    if name == 'quad':
        caps = """OpCapability GroupNonUniformQuad
OpCapability GroupNonUniformRotateKHR
OpCapability QuadControlKHR
OpExtension "SPV_KHR_subgroup_rotate"
OpExtension "SPV_KHR_quad_control" """
        constants.extend(['%four = OpConstant %u 4', '%eight = OpConstant %u 8',
                          '%delta = OpConstant %u 13'])
        ops, booleans = QUAD, (11, 12)
    elif name == 'scan':
        caps = 'OpCapability GroupNonUniformArithmetic\nOpCapability GroupNonUniformClustered'
        constants.extend(['%four = OpConstant %u 4', '%eight = OpConstant %u 8',
                          '%float = OpTypeFloat 32'])
        ops, booleans = SCAN, (7, 8, 9)
    else:
        caps = 'OpCapability GroupNonUniformVote\nOpCapability GroupNonUniformBallot'
        ops, booleans = BALLOT, (0, 1, 2, 3, 5, 6)
    for i in range(13):
        constants.append(f'%c{i} = OpConstant %u {lanes*i}')
        if i in booleans:
            stores.append(f'%v{i} = OpSelect %u %b{i} %one %zero')
        stores.extend([f'%i{i} = OpIAdd %u %id %c{i}',
                       f'%o{i} = OpAccessChain %ptr %dst %zero %i{i}',
                       f'OpStore %o{i} %v{i}'])
    return ASM.format(lanes=lanes, capabilities=caps, operations=ops,
                      constants='\n'.join(constants), stores='\n'.join(stores))


def generate(oracle, name):
    out = Path(sv.OUT)
    with tempfile.TemporaryDirectory() as tmp:
        sv.OUT = tmp
        path = Path(tmp) / (name + '.spv')
        sources = ([0, 7, 0, 4, 5, 0, 1, 0], [7]*8, [0, 0, 2, 0, 4])
        if name == 'quad':
            sources = (list(range(1, 9)), [0]*4 + [7, 8, 9, 10], [4, 0, 0, 6, 0, 3, 0, 1])
        if name == 'sg_loop':
            sources = ([7]*8, [1, 2, 4, 3, 0, 7, 6, 5], [0, 0, 4, 0, 1, 0, 4, 1])
        for seed, src in enumerate(sources, 1):
            subprocess.run(['spirv-as', '--target-env', 'vulkan1.2', '-o', path, '-'],
                           input=module(len(src), name), text=True, check=True)
            subprocess.run(['spirv-val', '--target-env', 'vulkan1.2', path], check=True)
            words = sv.read_spv(path)
            request = name + ' ' + ' '.join(map(str, src)) + '\n'
            expected = list(map(int, subprocess.check_output([oracle], input=request, text=True).split()))
            desc = dict(fmt='i', groups=(1, 1, 1), bindings=[(0, 0, len(src), 0),
                                                          (0, 1, len(expected), 1)])
            inputs = [src, [0xdeadbeef] * len(expected)]
            record = sv._build_hexw(words, desc, inputs, seed, (0, 0), False)
            result = sv.model_run(record, desc['bindings'])
            robust, actual, _, model = result
            if robust or model.fault or actual != expected:
                raise ValueError((seed, robust, model.fault, actual, expected))
            sv.emit(name, seed, words, desc, inputs, oracle_out=src + expected, model_cache=result)
        for suffix in ('hex', 'exp'):
            for file in Path(tmp).glob('*.' + suffix):
                (out / file.name).write_bytes(file.read_bytes())
    sv.OUT = str(out)


def helper_probe(oracle, name='fs_helper_quad'):
    out = Path(sv.OUT)
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / (name + '.spv')
        interlock = name == 'fs_interlock'
        source = 'fs_ordered' if interlock else name
        defines = ['-DPIXEL_INTERLOCK=1'] if interlock else []
        subprocess.run(['glslangValidator', '-V', '--target-env', 'vulkan1.2',
                        *defines, Path(sv.CORPUS) / (source + '.frag'), '-o', path], check=True)
        subprocess.run(['spirv-val', '--target-env', 'vulkan1.2', path], check=True)
        words = sv.read_spv(path)
        try:
            sv.OUT = tmp
            ordered = source == 'fs_ordered'
            masks = ((0, 0x8241920518239467, 0xfffffffffffffff0) if ordered
                     else (0, 0x8951342604, (1 << 40) - 1))
            for seed, mask in enumerate(masks, 1):
                g = dict(stage=4, count=64 if ordered else 40, vbase=0, inst=0,
                         help=mask, ordered=ordered and not interlock, interlock=interlock,
                         binds=[(0, 0, 68 if ordered else 82, 1, 7 << 16)])
                result = subprocess.check_output([oracle], input=f'{name} {mask}\n', text=True)
                sv.emit_gfx(name, seed, words, g, list(map(int, result.split())))
        finally:
            sv.OUT = str(out)
        for suffix in ('hex', 'exp'):
            for file in Path(tmp).glob('*.' + suffix):
                (out / file.name).write_bytes(file.read_bytes())


if __name__ == '__main__':
    helper_probe(sys.argv[1])
    helper_probe(sys.argv[1], 'fs_ordered')
    helper_probe(sys.argv[1], 'fs_interlock')
    for case in ('ballot', 'scan', 'quad', 'sg_loop'):
        generate(sys.argv[1], case)
