#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Generate corpus/alu64.spvasm — scalar-64 (i64/u64/f64) ALU coverage.

GLCompute LocalSize 8 1 1 exercising every g6lc_apu_alu64 opcode,
lane-serial across all 8 active lanes:

  int/uint arith : 126 SNegate 127* FNegate* 128 IAdd 129* FAdd
                   130 ISub 131* FSub 132 IMul 133* FMul
                   (* = f64 via fpnew_fma FP64)
  int compares   : 170..179 (IEqual INotEqual UGT SGT UGE SGE ULT SLT ULE SLE)
  fp compares    : 180..191 (FOrd*/FUnord* Equal/NotEqual/LessThan/
                   GreaterThan/LessThanEqual/GreaterThanEqual)
  shifts         : 194 LShr 195 AShr 196 Shl   (counts <32 and >=32)
  bitwise        : 197 Or 198 Xor 199 And 200 Not
  plus           : 64-bit OpPhi (selection merge) + OpSelect on uint64

Operands come from an input SSBO of OpTypeRuntimeArray %uint64 so
spirv-opt -O cannot constant-fold the ops (the _opt twin stays
bit-identical).  Lane iv reads its own slice in[iv*NELEM + k] of a
36-entry uint64 pool into Function vars, writes out[iv*NR + slot].
The pool mixes int edge patterns (hi32-only diffs, INT64_MIN/MAX, -1)
with fp64 specials (qNaN/sNaN/+Inf/-Inf/+-0/min-normal/subnormal/>24b
significand); OpBitcast gives each op its operand type.
"""

import sys

# ---------------------------------------------------------------- pool ----
POOL = [
    0x0000000000000000,  #  0 int 0          / fp +0.0
    0x8000000000000000,  #  1 int -2^63      / fp -0.0
    0x0000000000000001,  #  2 int 1          / fp min subnormal
    0xFFFFFFFFFFFFFFFF,  #  3 int -1         / fp qNaN (all-ones)
    0x7FFFFFFFFFFFFFFF,  #  4 int 2^63-1     / fp qNaN
    0x8000000000000001,  #  5 int -2^63+1    / fp -min subnormal
    0x0123456789ABCDEF,  #  6 int pattern    / fp small normal
    0xFEDCBA9876543210,  #  7 int pattern    / fp qNaN
    0x3FF0000000000000,  #  8               / fp 1.0
    0x4000000000000000,  #  9               / fp 2.0
    0x4008000000000000,  # 10               / fp 3.0
    0x7FF0000000000000,  # 11               / fp +Inf
    0xFFF0000000000000,  # 12               / fp -Inf
    0x7FF8000000000000,  # 13               / fp qNaN (canonical)
    0x7FF0000000000001,  # 14               / fp sNaN
    0x000FFFFFFFFFFFFF,  # 15               / fp max subnormal
    0x0010000000000000,  # 16               / fp min normal
    0x3FD0000000000000,  # 17               / fp 0.25
    0x4340000000000000,  # 18               / fp large (>24b sig)
    0xBFF0000000000000,  # 19               / fp -1.0
    0x0000000100000000,  # 20 int 2^32       / fp tiny
    0x00000000FFFFFFFF,  # 21 int 2^32-1     / fp tiny
    0x00000000FFFFFFFE,  # 22 int           / fp tiny
    0xFFFFFFFF00000000,  # 23 int -2^32      / fp -tiny
    0x0000000100000001,  # 24 int 2^32+1     / fp tiny
    0x5555555555555555,  # 25 pattern       / fp normal
    0xAAAAAAAAAAAAAAAA,  # 26 pattern       / fp qNaN
    0x3FF8000000000000,  # 27               / fp 1.5
    0x4000000000000001,  # 28               / fp 2.0+ulp
    0xC008000000000000,  # 29               / fp -3.0
    0x000000007FFFFFFF,  # 30 int 2^31-1     / fp tiny
    0xFFFFFFFF80000000,  # 31 int -2^31      / fp -tiny
    0x0000000000000021,  # 32 shift count 33
    0x0000000000000028,  # 33 shift count 40
    0x0000000000000005,  # 34 shift count 5
    0x000000000000003F,  # 35 shift count 63
]
NELEM = len(POOL)

OPS = {
    126: ('OpSNegate', 'i64'), 127: ('OpFNegate', 'f64'),
    128: ('OpIAdd', 'i64'), 129: ('OpFAdd', 'f64'),
    130: ('OpISub', 'i64'), 131: ('OpFSub', 'f64'),
    132: ('OpIMul', 'i64'), 133: ('OpFMul', 'f64'),
    170: ('OpIEqual', 'i64'), 171: ('OpINotEqual', 'i64'),
    172: ('OpUGreaterThan', 'u64'), 173: ('OpSGreaterThan', 'i64'),
    174: ('OpUGreaterThanEqual', 'u64'), 175: ('OpSGreaterThanEqual', 'i64'),
    176: ('OpULessThan', 'u64'), 177: ('OpSLessThan', 'i64'),
    178: ('OpULessThanEqual', 'u64'), 179: ('OpSLessThanEqual', 'i64'),
    180: ('OpFOrdEqual', 'f64'), 181: ('OpFUnordEqual', 'f64'),
    182: ('OpFOrdNotEqual', 'f64'), 183: ('OpFUnordNotEqual', 'f64'),
    184: ('OpFOrdLessThan', 'f64'), 185: ('OpFUnordLessThan', 'f64'),
    186: ('OpFOrdGreaterThan', 'f64'), 187: ('OpFUnordGreaterThan', 'f64'),
    188: ('OpFOrdLessThanEqual', 'f64'), 189: ('OpFUnordLessThanEqual', 'f64'),
    190: ('OpFOrdGreaterThanEqual', 'f64'), 191: ('OpFUnordGreaterThanEqual', 'f64'),
    194: ('OpShiftRightLogical', 'u64'), 195: ('OpShiftRightArithmetic', 'i64'),
    196: ('OpShiftLeftLogical', 'u64'),
    197: ('OpBitwiseOr', 'u64'), 198: ('OpBitwiseXor', 'u64'),
    199: ('OpBitwiseAnd', 'u64'), 200: ('OpNot', 'u64'),
}
CMP = set(range(170, 192))
UN = {126, 127, 200}

TESTS = []


def add(op, args):
    TESTS.append((op, list(args)))


# int/uint arithmetic
add(128, [6, 20]); add(128, [21, 24])
add(130, [7, 6]);  add(130, [0, 1])
add(132, [6, 20]); add(132, [3, 2]); add(132, [25, 26])
add(126, [6]);     add(126, [1])
add(200, [7]);     add(200, [26])
# fp64 arithmetic
add(129, [8, 9]);  add(129, [16, 17]); add(129, [13, 8])
add(131, [9, 8]);  add(131, [19, 8])
add(133, [8, 9]);  add(133, [18, 9])
add(127, [19])
# int compares: A hi32-vs-lo32 (a>b u&s), B INT64_MIN-vs-+ (a>b u, a<b s),
# C equal — the signed/unsigned discriminator is pair B
for op in range(170, 180):
    for pr in ((20, 21), (1, 8), (6, 6)):
        add(op, list(pr))
# fp64 compares: X 1.0<2.0 ordered, Y +0/-0 equal-via-both-zero,
# Z qNaN unordered
for op in range(180, 192):
    for pr in ((8, 9), (0, 1), (13, 8)):
        add(op, list(pr))
# shifts: counts <32 and >=32
add(194, [23, 32]); add(194, [24, 34])
add(195, [26, 34]); add(195, [1, 32])
add(196, [20, 33]); add(196, [30, 5])
# bitwise
add(197, [25, 26]); add(198, [25, 26]); add(199, [25, 26])
add(197, [6, 22]);  add(198, [6, 22]);  add(199, [6, 22])

NR = len(TESTS) + 2          # + OpPhi result + OpSelect result

lines = []
_id = [100]          # numeric ids start at %101 (%1/%2/%5 are reserved)


def nid():
    _id[0] += 1
    return '%%%d' % _id[0]


def emit(s):
    lines.append(s)


# ---- header ----------------------------------------------------------------
emit('               OpCapability Shader')
emit('               OpCapability Float64')
emit('               OpCapability Int64')
emit('               OpMemoryModel Logical GLSL450')
emit('               OpEntryPoint GLCompute %main "main" '
     '%gl_GlobalInvocationID %_ %__0')
emit('               OpExecutionMode %main LocalSize 8 1 1')
emit('OpDecorate %gl_GlobalInvocationID BuiltIn LocalInvocationIndex')
emit('OpDecorate %rtarr_in ArrayStride 8')
emit('OpDecorate %In Block')
emit('OpMemberDecorate %In 0 NonWritable')
emit('OpMemberDecorate %In 0 Offset 0')
emit('OpDecorate %_ NonWritable')
emit('OpDecorate %_ DescriptorSet 0')
emit('OpDecorate %_ Binding 0')
emit('OpDecorate %rtarr_out ArrayStride 8')
emit('OpDecorate %Out Block')
emit('OpMemberDecorate %Out 0 NonReadable')
emit('OpMemberDecorate %Out 0 Offset 0')
emit('OpDecorate %__0 NonReadable')
emit('OpDecorate %__0 DescriptorSet 0')
emit('OpDecorate %__0 Binding 1')
emit('          %1 = OpTypeVoid')
emit('          %2 = OpTypeFunction %1')
emit('       %uint = OpTypeInt 32 0')
emit('       %int = OpTypeInt 32 1')
emit('       %bool = OpTypeBool')
emit('     %double = OpTypeFloat 64')
emit('      %int64 = OpTypeInt 64 1')
emit('     %uint64 = OpTypeInt 64 0')
emit('%rtarr_in = OpTypeRuntimeArray %uint64')
emit('        %In = OpTypeStruct %rtarr_in')
emit('%ptr_stor_in = OpTypePointer StorageBuffer %In')
emit('          %_ = OpVariable %ptr_stor_in StorageBuffer')
emit('%rtarr_out = OpTypeRuntimeArray %uint64')
emit('       %Out = OpTypeStruct %rtarr_out')
emit('%ptr_stor_out = OpTypePointer StorageBuffer %Out')
emit('        %__0 = OpVariable %ptr_stor_out StorageBuffer')
emit('%ptr_in_u64 = OpTypePointer StorageBuffer %uint64')
emit('%ptr_out_u64 = OpTypePointer StorageBuffer %uint64')
emit('%ptr_func_u64 = OpTypePointer Function %uint64')
emit('%ptr_input_uint = OpTypePointer Input %uint')
emit('%gl_GlobalInvocationID = OpVariable %ptr_input_uint Input')
emit('        %u0 = OpConstant %uint 0')
emit('        %u1 = OpConstant %uint 1')
emit('      %%uNELEM = OpConstant %%uint %d' % NELEM)
emit('       %%uNR = OpConstant %%uint %d' % NR)
emit('        %z64 = OpConstant %uint64 0')
emit('        %o64 = OpConstant %uint64 1')
# canonical binary64 qNaN — fpnew_fma's NaN payload.  FP64 arith results
# are OpSelect'd to this when OpIsNan so the stored bits are identical
# under model (canonical) and lavapipe (its own NaN payload would
# otherwise differ — NaN payload is implementation-defined).
emit('     %qnan64 = OpConstant %uint64 0x7FF8000000000000')
emit('      %int_0 = OpConstant %int 0')
emit('       %main = OpFunction %1 None %2')
emit('          %5 = OpLabel')

# ---- pool vars (must precede all non-OpVariable instructions) --------------
for k in range(NELEM):
    emit('%%p%d = OpVariable %%ptr_func_u64 Function' % k)

# ---- load lane id + bases ---------------------------------------------------
emit(' %iv = OpLoad %uint %gl_GlobalInvocationID')
emit(' %inb = OpIMul %uint %iv %uNELEM')
emit(' %orb = OpIMul %uint %iv %uNR')

# ---- pool loads: in[iv*NELEM + k] -> %pk ----------------------------------
# element index for k = %inb + k, threaded as pidx (+1 each step)
pidx = '%inb'
prev_idx = '%inb'
for k in range(NELEM):
    if k:
        pidx = nid()
        emit(' %s = OpIAdd %%uint %s %%u1' % (pidx, prev_idx))
    prev_idx = pidx
    ac = nid()
    emit(' %s = OpAccessChain %%ptr_in_u64 %%_ %%int_0 %s' % (ac, pidx))
    lv = nid()
    emit(' %s = OpLoad %%uint64 %s' % (lv, ac))
    emit('               OpStore %%p%d %s' % (k, lv))

# ---- tests ------------------------------------------------------------------
oidx = '%orb'
slot = 0


def operand(k, oty):
    """emit load of pool var p<k> bitcast to the op's operand type."""
    tv = nid()
    emit(' %s = OpLoad %%uint64 %%p%d' % (tv, k))
    if oty == 'u64':
        return tv
    t = 'int64' if oty == 'i64' else 'double'
    cv = nid()
    emit(' %s = OpBitcast %%%s %s' % (cv, t, tv))
    return cv


def next_oidx():
    global oidx
    nv = nid()
    emit(' %s = OpIAdd %%uint %s %%u1' % (nv, oidx))
    oidx = nv
    return nv


def store_result(ru):
    """store uint64 result ru into out[%orb + slot]; bump slot index."""
    global oidx, slot
    ac = nid()
    emit(' %s = OpAccessChain %%ptr_out_u64 %%__0 %%int_0 %s' % (ac, oidx))
    emit('               OpStore %s %s' % (ac, ru))
    oidx = next_oidx()
    slot += 1


for op, args in TESTS:
    name, oty = OPS[op]
    is_cmp = op in CMP
    if op in UN:
        a = operand(args[0], oty)
        rty = 'uint64' if oty == 'u64' else \
            'int64' if oty == 'i64' else 'double'
        r = nid()
        emit(' %s = %s %%%s %s' % (r, name, rty, a))
    else:
        a = operand(args[0], oty)
        b = operand(args[1], oty)
        if is_cmp:
            r = nid()
            emit(' %s = %s %%bool %s %s' % (r, name, a, b))
        else:
            rty = 'uint64' if oty == 'u64' else \
                'int64' if oty == 'i64' else 'double'
            r = nid()
            emit(' %s = %s %%%s %s %s' % (r, name, rty, a, b))
    if is_cmp:
        ru = nid()
        emit(' %s = OpSelect %%uint64 %s %%o64 %%z64' % (ru, r))
    elif oty == 'u64':
        ru = r
    else:
        ru = nid()
        emit(' %s = OpBitcast %%uint64 %s' % (ru, r))
        if oty == 'f64':
            # FP64 arith (FNegate/FAdd/FSub/FMul): fold any NaN to the
            # canonical qNaN payload so lavapipe and fpnew agree bit-exact.
            iv2 = nid()
            emit(' %s = OpIsNan %%bool %s' % (iv2, r))
            fv = nid()
            emit(' %s = OpSelect %%uint64 %s %%qnan64 %s' % (fv, iv2, ru))
            ru = fv
    store_result(ru)

# ---- OpPhi uint64: loop-carried accumulator --------------------------------
# sum = 0; for i in 0..NELEM-1: sum += in[iv*NELEM + i]
# The uint64 accumulator is a loop phi (value,parent) — too big for
# spirv-opt to unroll, so the _opt twin keeps a real OpPhi.  The body
# also exercises a dynamic-index uint64 SSBO load + OpIAdd %uint64.
emit(' ; --- OpPhi uint64 (loop accumulator) ---')
emit('               OpBranch %lbl_pre')
emit('      %lbl_pre = OpLabel')
emit('               OpBranch %lbl_loop')
emit('     %lbl_loop = OpLabel')
emit(' %sphi = OpPhi %uint64 %z64 %lbl_pre %snext %lbl_body')
emit(' %iphi = OpPhi %uint %u0 %lbl_pre %inext %lbl_body')
emit(' %lcond = OpULessThan %bool %iphi %uNELEM')
emit('               OpLoopMerge %lbl_exit %lbl_body None')
emit('               OpBranchConditional %lcond %lbl_body %lbl_exit')
emit('      %lbl_body = OpLabel')
emit(' %eidx = OpIAdd %uint %inb %iphi')
emit(' %eac = OpAccessChain %ptr_in_u64 %_ %int_0 %eidx')
emit(' %se = OpLoad %uint64 %eac')
emit(' %snext = OpIAdd %uint64 %sphi %se')
emit(' %inext = OpIAdd %uint %iphi %u1')
emit('               OpBranch %lbl_loop')
emit('     %lbl_exit = OpLabel')
store_result('%sphi')

# ---- OpSelect uint64 -------------------------------------------------------
emit(' ; --- OpSelect uint64 ---')
emit(' %sela = OpLoad %uint64 %p20')
emit(' %selb = OpLoad %uint64 %p21')
emit(' %selai = OpBitcast %int64 %sela')
emit(' %selbi = OpBitcast %int64 %selb')
emit(' %selc = OpSGreaterThan %bool %selai %selbi')
emit(' %selr = OpSelect %uint64 %selc %sela %selb')
store_result('%selr')

emit('               OpReturn')
emit('               OpFunctionEnd')

sys.stdout.write('\n'.join(lines) + '\n')
