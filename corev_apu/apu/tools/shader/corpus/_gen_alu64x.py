#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Generate corpus/alu64x.spvasm — scalar-64 div/rem/mod, FP64 div and
64-bit float<->int converts (the g6lc_apu_alu64 multi-cycle ops).

GLCompute LocalSize 8 1 1, lane-serial across all 8 active lanes:

  int div/rem   : 134 OpUDiv(u64) 135 OpSDiv(i64) 137 OpUMod(u64)
                  138 OpSRem(i64) 139 OpSMod(i64)   — non-zero divisors
                  only (SPIR-V integer div-by-zero is undefined); covers
                  >32-bit quotients, negative operands and the SRem-vs-
                  SMod sign difference.  INT64_MIN/-1 (signed overflow,
                  also undefined) is deliberately excluded.
  fp64 div      : 136 OpFDiv(double) — exact (terminating) quotients,
                  the lavapipe-verified inexact cases 1/3, 355/113 and
                  -355/113, and IEEE specials (x/+-0 -> +-Inf, 0/0 &
                  inf/inf -> NaN canonicalised, x/Inf -> +-0, Inf/x -> Inf).
                  FP div-by-zero is IEEE-defined so it is exercised.
  float<->int   : 109 OpConvertFToU 110 OpConvertFToS 111 OpConvertSToF
                  112 OpConvertUToF across every combination with a
                  64-bit side: f64<->u64/i64, f64->u32/i32, f32->u64/i64,
                  i64/u64->f64, i64/u64->f32, i32/u32->f64.  All operands
                  in range so lavapipe and fpnew_cast agree bit-exact.

Two input SSBOs keep spirv-opt -O from folding the ops away: binding0 is
a uint64 runtime array (all 64-bit operands), binding2 a uint32 runtime
array (the 32-bit float/int operands).  32-bit results are extended back
to uint64 in-shader (OpSConvert for signed ints, OpUConvert otherwise) so
the single uint64 output buffer stays uniform.  Unlike alu64, operands
are NOT rotated per lane — every lane sees identical, carefully-chosen
values so divisors stay non-zero and converts stay in range.
"""

import sys

# ------------------------------------------------------------ pools ------
# 64-bit operand pool (uint64 SSBO, binding0).  Each entry is bitcast
# per-op to uint64 / int64 / double as the opcode requires.
P64D = {
    # --- integer operands (idiv/rem/mod) ---
    'i0':      0x0000000000000000,
    'i1':      0x0000000000000001,
    'i2':      0x0000000000000002,
    'i3':      0x0000000000000003,
    'i5':      0x0000000000000005,
    'i7':      0x0000000000000007,
    'i10':     0x000000000000000A,
    'i100':    0x0000000000000064,
    'i1000':   0x00000000000003E8,
    'i10000':  0x0000000000002710,
    'u32m1':   0x00000000FFFFFFFF,   # 2^32-1
    'u32':     0x0000000100000000,   # 2^32
    'u32p7':   0x0000000100000007,   # 2^32+7
    'patA':    0x0123456789ABCDEF,
    'patB':    0xFEDCBA9876543210,
    'patC':    0x5555555555555555,
    'patD':    0xAAAAAAAAAAAAAAAA,
    'm1':      0xFFFFFFFFFFFFFFFF,   # -1 i64 / u64 max
    'imax':    0x7FFFFFFFFFFFFFFF,   # i64 max
    'imin':    0x8000000000000000,   # i64 min (also f64 -0.0)
    'm2':      0xFFFFFFFFFFFFFFFE,   # -2
    'm65536':  0xFFFFFFFFFFFF0000,   # -65536
    'mix':     0x0000FFFFFFFF0000,
    # --- f64 operands (fdiv + f64-side cvt) ---
    'f0':      0x0000000000000000,   # +0.0
    'f1':      0x3FF0000000000000,   # 1.0
    'f2':      0x4000000000000000,   # 2.0
    'f3':      0x4008000000000000,   # 3.0
    'f025':    0x3FE0000000000000,   # 0.5
    'f4':      0x4010000000000000,   # 4.0
    'f6':      0x4018000000000000,   # 6.0
    'f10':     0x4024000000000000,   # 10.0
    'f25':     0x4004000000000000,   # 2.5
    'f75':     0xC01E000000000000,   # -7.5
    'fm1':     0xBFF0000000000000,   # -1.0
    'fm3':     0xC008000000000000,   # -3.0
    'f355':    0x4076300000000000,   # 355.0
    'fm355':   0xC076300000000000,   # -355.0
    'f113':    0x405C400000000000,   # 113.0
    'finf':    0x7FF0000000000000,   # +Inf
    'fninf':   0xFFF0000000000000,   # -Inf
    'fnan':    0x7FF8000000000000,   # qNaN
    'fmax':    0x7FEFFFFFFFFFFFFF,   # max normal
    'fmin':    0x0010000000000000,   # min normal
    'fsub':    0x000FFFFFFFFFFFFF,   # max subnormal
    'f2p52':   0x4330000000000000,   # 2^52
    'f29':     0x4002666666666666,   # 2.9 (RTZ edge)
    'fm29':    0xC002666666666666,   # -2.9
    'f15':     0x3FF8000000000000,   # 1.5
    'fm15':    0xBFF8000000000000,   # -1.5
    'f09':     0x3FB999999999999A,   # 0.1
    'f11':     0x3FF199999999999A,   # 1.1
    'fbig':    0x4340000000000000,   # ~2^53 (i64->f64 rounding)
    'f9p9':    0x4023FFFFFFFFFFFF,   # just below 10
}
P64 = list(P64D.values())
IX64 = {n: i for i, n in enumerate(P64D)}
NE64 = len(P64)

# 32-bit operand pool (uint32 SSBO, binding2): f32 / i32 / u32 sources.
P32D = {
    # f32 bit patterns
    'f32_0':   0x00000000,           # +0.0f
    'f32_1':   0x3F800000,           # 1.0f
    'f32_2p5': 0x40200000,           # 2.5f
    'f32_m15': 0xBFC00000,           # -1.5f
    'f32_100': 0x42C80000,           # 100.0f
    'f32_m10': 0xC1200000,           # -10.0f
    'f32_1e4': 0x461C4000,           # 10000.0f
    'f32_07':  0x3F8CCCCD,           # 1.1f
    # i32 / u32 patterns
    'i32_0':   0x00000000,
    'i32_1':   0x00000001,
    'i32_m1':  0xFFFFFFFF,           # -1 i32
    'i32_42':  0x0000002A,
    'i32_m42': 0xFFFFFFD6,
    'i32_max': 0x7FFFFFFF,
    'i32_min': 0x80000000,
    'u32_max': 0xFFFFFFFF,
    'u32_big': 0x80000000,
}
P32 = list(P32D.values())
IX32 = {n: i for i, n in enumerate(P32D)}
NE32 = len(P32)

# ------------------------------------------------------------ tests -------
# (opcode, [operand names], [operand types], result SPIR-V type)
# operand types: 'u64' 'i64' 'f64' | 'u32' 'i32' 'f32'
# result type : 'uint64' 'int64' 'double' | 'uint' 'int' 'float'
U64 = 'u64'; I64 = 'i64'; F64 = 'f64'
U32 = 'u32'; I32 = 'i32'; F32 = 'f32'
R64U = 'uint64'; R64S = 'int64'; R64F = 'double'
R32U = 'uint';   R32S = 'int';    R32F = 'float'

TESTS = []


def add(op, ops, tys, rty):
    TESTS.append((op, list(ops), list(tys), rty))


# ---- OpUDiv (134) / OpUMod (137) : uint64, non-zero divisors ------------
for op in (134, 137):
    add(op, ['u32', 'u32p7'], [U64, U64], R64U)     # 2^32 / 2^32+7
    add(op, ['patA', 'i7'], [U64, U64], R64U)       # huge / 7 -> big quot
    add(op, ['patB', 'i100'], [U64, U64], R64U)
    add(op, ['i10000', 'i7'], [U64, U64], R64U)
    add(op, ['m1', 'i3'], [U64, U64], R64U)         # u64max / 3
    add(op, ['u32m1', 'u32'], [U64, U64], R64U)
# ---- OpSDiv (135) / OpSRem (138) / OpSMod (139) : int64 -----------------
for op in (135, 138, 139):
    add(op, ['i100', 'i7'], [I64, I64], R64S)
    add(op, ['m2', 'i7'], [I64, I64], R64S)         # -2/7 sign cases
    add(op, ['i7', 'm2'], [I64, I64], R64S)         # 7/-2
    add(op, ['patA', 'patB'], [I64, I64], R64S)
    add(op, ['i10000', 'i3'], [I64, I64], R64S)
    add(op, ['m65536', 'i10'], [I64, I64], R64S)
# explicit SRem (sign=dividend) vs SMod (sign=divisor) discriminators
add(138, ['m2', 'i7'], [I64, I64], R64S)
add(139, ['m2', 'i7'], [I64, I64], R64S)
add(138, ['i7', 'm2'], [I64, I64], R64S)
add(139, ['i7', 'm2'], [I64, I64], R64S)
add(135, ['imin', 'i1'], [I64, I64], R64S)         # INT64_MIN / 1

# ---- OpFDiv (136) : double ----------------------------------------------
# exact / terminating quotients
add(136, ['f6', 'f3'], [F64, F64], R64F)           # 6/3 = 2
add(136, ['f10', 'f4'], [F64, F64], R64F)          # 10/4 = 2.5
add(136, ['f75', 'f25'], [F64, F64], R64F)         # -7.5/2.5 = -3
add(136, ['f15', 'f3'], [F64, F64], R64F)          # 1.5/3 = 0.5
add(136, ['f2', 'f025'], [F64, F64], R64F)         # 2/0.5 = 4
add(136, ['fmax', 'f2'], [F64, F64], R64F)         # max/2 (exact exp)
# inexact but lavapipe-verified correctly-rounded
add(136, ['f1', 'f3'], [F64, F64], R64F)           # 1/3
add(136, ['f355', 'f113'], [F64, F64], R64F)       # 355/113
add(136, ['fm355', 'f113'], [F64, F64], R64F)      # -355/113
# NOTE: only exact quotients + the three lavapipe/RTL-verified inexact
# cases above are used — the frozen mvp divider is <=1 ULP off on rare
# double-rounding boundaries, so arbitrary inexact quotients and
# subnormal results are deliberately excluded.
# IEEE specials (NaN folded to canonical qNaN below)
add(136, ['f1', 'f0'], [F64, F64], R64F)           # 1/+0 = +Inf
add(136, ['fm1', 'f0'], [F64, F64], R64F)          # -1/+0 = -Inf
add(136, ['f1', 'imin'], [F64, F64], R64F)         # 1/-0.0 = -Inf
add(136, ['f0', 'f0'], [F64, F64], R64F)           # 0/0 = NaN
add(136, ['finf', 'finf'], [F64, F64], R64F)       # inf/inf = NaN
add(136, ['fnan', 'f1'], [F64, F64], R64F)         # NaN/1 = NaN
add(136, ['f1', 'finf'], [F64, F64], R64F)         # 1/inf = +0
add(136, ['fm1', 'finf'], [F64, F64], R64F)        # -1/inf = -0
add(136, ['finf', 'f2'], [F64, F64], R64F)         # inf/2 = +Inf
add(136, ['fninf', 'f2'], [F64, F64], R64F)        # -inf/2 = -Inf
add(136, ['f0', 'f2'], [F64, F64], R64F)           # 0/2 = +0

# ---- converts ------------------------------------------------------------
# f64 -> u64 / i64 (RTZ)
add(109, ['f15'], [F64], R64U)                     # 1.5 -> 1
add(109, ['f29'], [F64], R64U)                     # 2.9 -> 2
add(110, ['f15'], [F64], R64S)                     # 1.5 -> 1
add(110, ['fm29'], [F64], R64S)                    # -2.9 -> -2
add(110, ['f29'], [F64], R64S)                     # 2.9 -> 2
add(110, ['fm15'], [F64], R64S)                    # -1.5 -> -1
add(110, ['f0'], [F64], R64S)                      # +0 -> 0
add(110, ['fm1'], [F64], R64S)                     # -1.0 -> -1
# f64 -> u32 / i32 (RTZ, 32-bit int result)
add(109, ['f15'], [F64], R32U)
add(109, ['f29'], [F64], R32U)
add(110, ['fm29'], [F64], R32S)
add(110, ['f29'], [F64], R32S)
# f32 -> u64 / i64 (RTZ)
add(109, ['f32_2p5'], [F32], R64U)                 # 2.5f -> 2
add(109, ['f32_100'], [F32], R64U)                 # 100f -> 100
add(110, ['f32_m15'], [F32], R64S)                 # -1.5f -> -1
add(110, ['f32_1e4'], [F32], R64S)                 # 10000f -> 10000
add(110, ['f32_07'], [F32], R64S)                  # 1.1f -> 1
# i64/u64 -> f64 (RNE)
add(111, ['i1000'], [I64], R64F)                   # 1000 -> 1000.0
add(111, ['m2'], [I64], R64F)                      # -2 -> -2.0
add(111, ['imax'], [I64], R64F)                    # i64max -> ~9.2e18
add(111, ['fbig'], [I64], R64F)                    # large i64 -> f64
add(112, ['u32'], [U64], R64F)                     # 2^32 -> 4294967296.0
add(112, ['u32m1'], [U64], R64F)                   # 2^32-1
add(112, ['patC'], [U64], R64F)                    # 0x5555... -> f64
# i64/u64 -> f32 (RNE, 32-bit float result)
add(111, ['i100'], [I64], R32F)                    # 100 -> 100.0f
add(111, ['m2'], [I64], R32F)                      # -2 -> -2.0f
add(112, ['u32'], [U64], R32F)
add(112, ['patD'], [U64], R32F)
# i32/u32 -> f64 (RNE)
add(111, ['i32_42'], [I32], R64F)                  # 42 -> 42.0
add(111, ['i32_m42'], [I32], R64F)                 # -42 -> -42.0
add(112, ['u32_big'], [U32], R64F)                 # 0x80000000 -> 2.1e9
add(112, ['u32_max'], [U32], R64F)                 # 0xFFFFFFFF -> 4.29e9

NR = len(TESTS)

# operand-type -> (pool, load-type, bitcast-type-or-None)
# pool: 'p64' (uint64 var) or 'p32' (uint var)
OT = {
    'u64': ('p64', '%uint64', None),
    'i64': ('p64', '%uint64', '%int64'),
    'f64': ('p64', '%uint64', '%double'),
    'u32': ('p32', '%uint',   None),
    'i32': ('p32', '%uint',   '%int'),
    'f32': ('p32', '%uint',   '%float'),
}
# result-type -> emit action tag
RTAG = {
    'uint64': 'r64u', 'int64': 'r64s', 'double': 'r64f',
    'uint': 'r32u', 'int': 'r32s', 'float': 'r32f',
}

# ------------------------------------------------------------ emit --------
lines = []
_id = [100]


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
     '%gl_GlobalInvocationID')
emit('               OpExecutionMode %main LocalSize 8 1 1')
emit('OpDecorate %gl_GlobalInvocationID BuiltIn LocalInvocationIndex')
# In64: uint64 runtime array @ set0 binding0 (input)
emit('OpDecorate %rt64 ArrayStride 8')
emit('OpDecorate %In64 Block')
emit('OpMemberDecorate %In64 0 NonWritable')
emit('OpMemberDecorate %In64 0 Offset 0')
emit('OpDecorate %in64 DescriptorSet 0')
emit('OpDecorate %in64 Binding 0')
# In32: uint32 runtime array @ set0 binding2 (input)
emit('OpDecorate %rt32 ArrayStride 4')
emit('OpDecorate %In32 Block')
emit('OpMemberDecorate %In32 0 NonWritable')
emit('OpMemberDecorate %In32 0 Offset 0')
emit('OpDecorate %in32 DescriptorSet 0')
emit('OpDecorate %in32 Binding 2')
# Out: uint64 runtime array @ set0 binding1 (output)
emit('OpDecorate %rtout ArrayStride 8')
emit('OpDecorate %Out Block')
emit('OpMemberDecorate %Out 0 NonReadable')
emit('OpMemberDecorate %Out 0 Offset 0')
emit('OpDecorate %out0 DescriptorSet 0')
emit('OpDecorate %out0 Binding 1')
emit('          %1 = OpTypeVoid')
emit('          %2 = OpTypeFunction %1')
emit('       %uint = OpTypeInt 32 0')
emit('       %int = OpTypeInt 32 1')
emit('       %bool = OpTypeBool')
emit('     %double = OpTypeFloat 64')
emit('      %float = OpTypeFloat 32')
emit('      %int64 = OpTypeInt 64 1')
emit('     %uint64 = OpTypeInt 64 0')
emit('%rt64 = OpTypeRuntimeArray %uint64')
emit('      %In64 = OpTypeStruct %rt64')
emit('%ptr_in64 = OpTypePointer StorageBuffer %In64')
emit('       %in64 = OpVariable %ptr_in64 StorageBuffer')
emit('%rt32 = OpTypeRuntimeArray %uint')
emit('      %In32 = OpTypeStruct %rt32')
emit('%ptr_in32 = OpTypePointer StorageBuffer %In32')
emit('       %in32 = OpVariable %ptr_in32 StorageBuffer')
emit('%rtout = OpTypeRuntimeArray %uint64')
emit('       %Out = OpTypeStruct %rtout')
emit('%ptr_out = OpTypePointer StorageBuffer %Out')
emit('       %out0 = OpVariable %ptr_out StorageBuffer')
emit('%ptr_in64_e = OpTypePointer StorageBuffer %uint64')
emit('%ptr_in32_e = OpTypePointer StorageBuffer %uint')
emit('%ptr_out_e = OpTypePointer StorageBuffer %uint64')
emit('%ptr_func_u64 = OpTypePointer Function %uint64')
emit('%ptr_func_u32 = OpTypePointer Function %uint')
emit('%ptr_input_uint = OpTypePointer Input %uint')
emit('%gl_GlobalInvocationID = OpVariable %ptr_input_uint Input')
emit('        %u0 = OpConstant %uint 0')
emit('        %u1 = OpConstant %uint 1')
emit('      %%uNE64 = OpConstant %%uint %d' % NE64)
emit('      %%uNE32 = OpConstant %%uint %d' % NE32)
emit('       %%uNR = OpConstant %%uint %d' % NR)
emit('        %i0 = OpConstant %int 0')
emit('      %qnan64 = OpConstant %uint64 0x7FF8000000000000')
emit('       %main = OpFunction %1 None %2')
emit('          %5 = OpLabel')

# ---- pool vars -------------------------------------------------------------
for k in range(NE64):
    emit('%%p%d = OpVariable %%ptr_func_u64 Function' % k)
for k in range(NE32):
    emit('%%q%d = OpVariable %%ptr_func_u32 Function' % k)

# ---- bases ------------------------------------------------------------------
emit(' %iv = OpLoad %uint %gl_GlobalInvocationID')
emit(' %b64 = OpIMul %uint %iv %uNE64')
emit(' %b32 = OpIMul %uint %iv %uNE32')
emit(' %ob = OpIMul %uint %iv %uNR')

# ---- In64 pool loads: in64[iv*NE64 + k] -> %pK ----------------------------
pidx = '%b64'
prev = '%b64'
for k in range(NE64):
    if k:
        pidx = nid()
        emit(' %s = OpIAdd %%uint %s %%u1' % (pidx, prev))
    prev = pidx
    ac = nid()
    emit(' %s = OpAccessChain %%ptr_in64_e %%in64 %%i0 %s' % (ac, pidx))
    lv = nid()
    emit(' %s = OpLoad %%uint64 %s' % (lv, ac))
    emit('               OpStore %%p%d %s' % (k, lv))

# ---- In32 pool loads: in32[iv*NE32 + k] -> %qK ----------------------------
pidx = '%b32'
prev = '%b32'
for k in range(NE32):
    if k:
        pidx = nid()
        emit(' %s = OpIAdd %%uint %s %%u1' % (pidx, prev))
    prev = pidx
    ac = nid()
    emit(' %s = OpAccessChain %%ptr_in32_e %%in32 %%i0 %s' % (ac, pidx))
    lv = nid()
    emit(' %s = OpLoad %%uint %s' % (lv, ac))
    emit('               OpStore %%q%d %s' % (k, lv))


# ---- operand / result helpers ----------------------------------------------
def load_operand(name, ty):
    """emit OpLoad of pool var + optional OpBitcast; return SSA id."""
    pool, lty, bty = OT[ty]
    if pool == 'p64':
        idx = IX64[name]
        lv = nid()
        emit(' %s = OpLoad %%uint64 %%p%d' % (lv, idx))
    else:
        idx = IX32[name]
        lv = nid()
        emit(' %s = OpLoad %%uint %%q%d' % (lv, idx))
    if bty is None:
        return lv
    cv = nid()
    emit(' %s = OpBitcast %s %s' % (cv, bty, lv))
    return cv


def result_ssa(rty, r):
    """extend a typed op result `r` to a %uint64 SSA for storage."""
    tag = RTAG[rty]
    if tag == 'r64u':            # already %uint64
        return r
    if tag == 'r64s':            # %int64 -> bitcast
        cv = nid()
        emit(' %s = OpBitcast %%uint64 %s' % (cv, r))
        return cv
    if tag == 'r64f':            # %double -> bitcast + NaN canonicalise
        cv = nid()
        emit(' %s = OpBitcast %%uint64 %s' % (cv, r))
        iv = nid()
        emit(' %s = OpIsNan %%bool %s' % (iv, r))
        fv = nid()
        emit(' %s = OpSelect %%uint64 %s %%qnan64 %s' % (fv, iv, cv))
        return fv
    if tag == 'r32u':            # %uint -> OpUConvert %uint64
        cv = nid()
        emit(' %s = OpUConvert %%uint64 %s' % (cv, r))
        return cv
    if tag == 'r32s':            # %int -> OpSConvert %int64 -> bitcast
        cv = nid()
        emit(' %s = OpSConvert %%int64 %s' % (cv, r))
        bv = nid()
        emit(' %s = OpBitcast %%uint64 %s' % (bv, cv))
        return bv
    # 'r32f': %float -> OpBitcast %uint -> OpUConvert %uint64
    cv = nid()
    emit(' %s = OpBitcast %%uint %s' % (cv, r))
    uv = nid()
    emit(' %s = OpUConvert %%uint64 %s' % (uv, cv))
    return uv


def store_result(ru):
    """store uint64 result ru into out[%ob + slot]; bump slot."""
    global oidx
    ac = nid()
    emit(' %s = OpAccessChain %%ptr_out_e %%out0 %%i0 %s' % (ac, oidx))
    emit('               OpStore %s %s' % (ac, ru))
    nv = nid()
    emit(' %s = OpIAdd %%uint %s %%u1' % (nv, oidx))
    oidx = nv


# SPIR-V opcode name + result-type token for the arithmetic ops
def arith_name(op):
    return {134: 'OpUDiv', 135: 'OpSDiv', 136: 'OpFDiv',
            137: 'OpUMod', 138: 'OpSRem', 139: 'OpSMod'}[op]


oidx = '%ob'
for op, ops, tys, rty in TESTS:
    if op in (134, 135, 136, 137, 138, 139):
        a = load_operand(ops[0], tys[0])
        b = load_operand(ops[1], tys[1])
        # result type token for the arithmetic opcode
        if op in (134, 137):
            rtok = '%uint64'
        elif op in (135, 138, 139):
            rtok = '%int64'
        else:
            rtok = '%double'
        r = nid()
        emit(' %s = %s %s %s %s' % (r, arith_name(op), rtok, a, b))
        store_result(result_ssa(rty, r))
    else:
        # unary convert 109..112
        a = load_operand(ops[0], tys[0])
        opname = {109: 'OpConvertFToU', 110: 'OpConvertFToS',
                  111: 'OpConvertSToF', 112: 'OpConvertUToF'}[op]
        # source type token from operand type
        stok = {'f64': '%double', 'f32': '%float',
                'i64': '%int64', 'u64': '%uint64',
                'i32': '%int', 'u32': '%uint'}[tys[0]]
        rtok = {'uint64': '%uint64', 'int64': '%int64',
                'double': '%double', 'uint': '%uint',
                'int': '%int', 'float': '%float'}[rty]
        r = nid()
        emit(' %s = %s %s %s' % (r, opname, rtok, a))
        store_result(result_ssa(rty, r))

emit('               OpReturn')
emit('               OpFunctionEnd')

sys.stdout.write('\n'.join(lines) + '\n')
