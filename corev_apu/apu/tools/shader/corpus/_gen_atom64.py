#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Generate corpus/atom64.spvasm -> atom64.spv (+ atom64_opt.spv).

GLCompute LocalSize 8 1 1 exercising all fifteen 64-bit integer atomic
opcodes (SPIR-V 227..242, OpCapability Int64 + Int64Atomics) on BOTH
StorageBuffer (Uniform/BufferBlock SSBO) and Workgroup (shared slab)
u64 storage — the shaderBufferInt64Atomics + shaderSharedInt64Atomics
pair the RTL's f_atomic64 / W_ATS0H / W_ATSW0 / W_ATSW1 path implements.

Determinism contract (model == lavapipe == RTL, bit-exact):
  * Commutative ops  {232 IInc,233 IDec,234 IAdd,235 ISub,236 SMin,
    237 UMin,238 SMax,239 UMax,240 And,241 Or,242 Xor} run all 8 lanes
    against ONE shared slot per op.  The per-lane atomic *return* is
    arbitration-order dependent so it is never stored; only the final
    accumulated slot value is observed (SSBO: read back by the harness;
    Workgroup: copied out after a control barrier).  Final values are
    order-independent -> deterministic, and the contention exercises
    the 64-bit forwarding path (at_fwd_64_q) plus carry across
    bit31->32 and signed-vs-unsigned min/max edges.
  * Non-commutative ops {227 Load,228 Store,229 Exchange,230 CAS} use a
    dedicated slot per lane -> the returned old value and the stored
    new value are both deterministic and are captured explicitly.
    CAS derives its comparator from the slot's live value XOR a lane
    parity select, giving deterministic hit (even lanes) and miss
    (odd lanes) paths for ANY slot initial value.

Memory map (all indices are uint64 *elements*, ArrayStride 8):
  binding0 (input SSBO, read-only): lane i operand bank at
      in[i*INP_STRIDE + j], j in 0..15.  Slots 0..8 = commutative op
      values, 9..11 = non-comm Store/Exchange/CAS values, 12..15 =
      workgroup dedicated-slot init values.  Filled by atom64_in().
  binding1 (output SSBO, atomic workspace + result log):
      0..10   SSBO commutative shared atomic slots (infn pre-fills)
      16..47  SSBO non-comm dedicated slots   16+op*8+lane
      64..95  SSBO non-comm old-value log     64+op*8+lane
      128..   workgroup result slices, lane i at 128+i*WG_STRIDE,
              WG_STRIDE=19: j=op*2+{0:old,1:new} for the 4 non-comm
              ops (j0..7) then the 11 comm shared finals (j8..18).
  Workgroup slab (on-chip, NOT an SSBO -> cannot be infn-prefilled):
      wg[0..10]   commutative shared slots, OpStore-initialised to a
                  per-op u64 constant by every lane (same value ->
                  deterministic) before barrier #1.
      wg[16..47]  non-comm dedicated slots 16+op*8+lane, OpStore'd
                  the lane's own init operand (ops[12..15]).
      barrier #1 orders init before atomics; barrier #2 orders the
      comm atomics before the shared-final readback.

atom64_in() in shader_vectors.py MUST mirror the operand/init layout
above (it is the authoritative init data; this file documents the
same constants).  spirv-opt -O cannot fold the atomics (side effects)
nor the SSBO-sourced operands.
"""

import sys

# ------------------------------------------------------------- layout ----
INP_STRIDE = 16          # uint64 operand slots per lane (binding0)
NLANE = 8

# commutative ops: (opcode, mnemonic, operand-slot j or None, wg-init const)
# order fixes the shared-slot index (0..10) for both SSBO and Workgroup.
COMM = [
    (232, 'OpAtomicIIncrement', None, 0x0000000100000000),
    (233, 'OpAtomicIDecrement', None, 0x0000000100000000),
    (234, 'OpAtomicIAdd',       0,    0x7FFFFFFFFFFFFFFF),
    (235, 'OpAtomicISub',       1,    0x8000000000000000),
    (236, 'OpAtomicSMin',       2,    0x8000000000000000),
    (237, 'OpAtomicUMin',       3,    0xFFFFFFFFFFFFFFFF),
    (238, 'OpAtomicSMax',       4,    0x8000000000000000),
    (239, 'OpAtomicUMax',       5,    0x0000000000000000),
    (240, 'OpAtomicAnd',        6,    0xFFFFFFFFFFFFFFFF),
    (241, 'OpAtomicOr',         7,    0x0000000000000000),
    (242, 'OpAtomicXor',        8,    0xFFFFFFFFFFFFFFFF),
]
# non-commutative ops: (opcode, mnemonic, operand-slot j or None,
#                       needs_cmp, wg-init operand slot)
# order fixes the dedicated-slot op index (0..3).
NONCOMM = [
    (227, 'OpAtomicLoad',            None, False, 12),
    (228, 'OpAtomicStore',           9,    False, 13),
    (229, 'OpAtomicExchange',        10,   False, 14),
    (230, 'OpAtomicCompareExchange', 11,   True,  15),
]

COMM_S_BASE = 0           # SSBO comm shared slots 0..10
NC_S_BASE = 16            # SSBO non-comm dedicated 16+op*8+lane
OLD_S_BASE = 64           # SSBO non-comm old log    64+op*8+lane
WG_OUT_BASE = 128         # workgroup result slices
WG_STRIDE = 19            # per-lane workgroup result words (u64)
WG_NCOMM_BASE = 16        # workgroup dedicated slots 16+op*8+lane
WG_ARR = 64               # workgroup slab u64 slots (>= 16+3*8+7=47)

N_OUT_U64 = WG_OUT_BASE + NLANE * WG_STRIDE   # 280
OUT_WORDS = N_OUT_U64 * 2                     # 560 (binding1, 32-bit)
IN_WORDS = NLANE * INP_STRIDE * 2             # 256 (binding0, 32-bit)

lines = []
_id = [200]              # numeric ids start high; named ids are symbolic


def nid():
    _id[0] += 1
    return '%%%d' % _id[0]


def emit(s):
    lines.append(s)


# ---- constant caches -------------------------------------------------------
_uc = {}                 # uint const value -> id
_u64c = {}               # uint64 const value -> id


def uconst(v):
    if v not in _uc:
        i = nid()
        _uc[v] = i
        emit(f' {i} = OpConstant %uint {v}')
    return _uc[v]


def u64const(v):
    if v not in _u64c:
        i = nid()
        _u64c[v] = i
        emit(f' {i} = OpConstant %uint64 0x{v & 0xFFFFFFFFFFFFFFFF:016X}')
    return _u64c[v]


# ---- header ----------------------------------------------------------------
emit('               OpCapability Shader')
emit('               OpCapability Int64')
emit('               OpCapability Int64Atomics')
emit('               OpMemoryModel Logical GLSL450')
emit('               OpEntryPoint GLCompute %main "main" %ivar')
emit('               OpExecutionMode %main LocalSize 8 1 1')
emit('        OpDecorate %ivar BuiltIn LocalInvocationIndex')
emit('        OpDecorate %in_arr ArrayStride 8')
emit('        OpDecorate %In BufferBlock')
emit('        OpMemberDecorate %In 0 Offset 0')
emit('        OpMemberDecorate %In 0 NonWritable')
emit('        OpDecorate %in_var DescriptorSet 0')
emit('        OpDecorate %in_var Binding 0')
emit('        OpDecorate %out_arr ArrayStride 8')
emit('        OpDecorate %Out BufferBlock')
emit('        OpMemberDecorate %Out 0 Offset 0')
emit('        OpDecorate %out_var DescriptorSet 0')
emit('        OpDecorate %out_var Binding 1')
emit('        OpDecorate %wg_arr ArrayStride 8')

# ---- types / constants / globals -------------------------------------------
emit('          %1 = OpTypeVoid')
emit('          %2 = OpTypeFunction %1')
emit('        %uint = OpTypeInt 32 0')
emit('      %uint64 = OpTypeInt 64 0')
emit('      %bool = OpTypeBool')
emit(' %ptr_in_u64 = OpTypePointer Uniform %uint64')
emit(' %ptr_out_u64 = OpTypePointer Uniform %uint64')
emit('  %ptr_wg_u64 = OpTypePointer Workgroup %uint64')
emit('%ptr_input_uint = OpTypePointer Input %uint')
# fixed uint constants used as access-chain member index / small literals
_u0 = uconst(0)             # member index 0 for the single-member structs
_u1 = uconst(1)             # Device atomic scope
_u2 = uconst(2)             # Workgroup scope (barrier)
_u264 = uconst(264)         # barrier memory-semantics mask (glslang parity)
_u16 = uconst(INP_STRIDE)   # operand-bank stride (uint64 elements)
_u19 = uconst(WG_STRIDE)    # workgroup result stride
_uWGARR = uconst(WG_ARR)    # workgroup slab length (uint64 elements)

# array/struct/pointer types that need the constants above
emit('%in_arr = OpTypeRuntimeArray %uint64')
emit('        %In = OpTypeStruct %in_arr')
emit('%out_arr = OpTypeRuntimeArray %uint64')
emit('        %Out = OpTypeStruct %out_arr')
emit(f'  %wg_arr = OpTypeArray %uint64 {_uWGARR}')
emit('%ptr_in_struct = OpTypePointer Uniform %In')
emit('%ptr_out_struct = OpTypePointer Uniform %Out')
emit('  %ptr_wg_arr = OpTypePointer Workgroup %wg_arr')

# Pre-declare EVERY constant the function body references so no
# OpConstant is emitted inside OpFunction..OpFunctionEnd (illegal).
# uconst/u64const cache by value, so later calls just return the id.
_u64consts = {iv for _o, _n, _j, iv in COMM} | {1}   # wg-init + CAS xor
for _v in (set(range(0, 41)) | {64, 72, 80, 88, 128, 264}):
    uconst(_v)
for _v in _u64consts:
    u64const(_v)

emit('   %in_var = OpVariable %ptr_in_struct Uniform')
emit('  %out_var = OpVariable %ptr_out_struct Uniform')
emit('   %wg_var = OpVariable %ptr_wg_arr Workgroup')
emit('     %ivar = OpVariable %ptr_input_uint Input')

emit('       %main = OpFunction %1 None %2')
emit('          %5 = OpLabel')

# ---- lane id + operand bank base ------------------------------------------
emit('   %lane = OpLoad %uint %ivar')
_inbase = nid()
emit(f' {_inbase} = OpIMul %uint %lane {_u16}')

# ---- operand loads: ops[j] = in[lane*INP_STRIDE + j] ----------------------
ops = []
for j in range(INP_STRIDE):
    if j == 0:
        eidx = _inbase
    else:
        eidx = nid()
        emit(f' {eidx} = OpIAdd %uint {_inbase} {uconst(j)}')
    ac = nid()
    emit(f' {ac} = OpAccessChain %ptr_in_u64 %in_var {_u0} {eidx}')
    lv = nid()
    emit(f' {lv} = OpLoad %uint64 {ac}')
    ops.append(lv)


# ---- helpers -----------------------------------------------------------------
def _ac(ptrty, var, idx, member=True):
    """emit OpAccessChain.  member=True (SSBO struct): indices are
    {member-0, elem}; member=False (Workgroup array): {elem} only."""
    r = nid()
    if member:
        emit(f' {r} = OpAccessChain %{ptrty} %{var} {_u0} {idx}')
    else:
        emit(f' {r} = OpAccessChain %{ptrty} %{var} {idx}')
    return r


def _ld_u64(ptr):
    r = nid()
    emit(f' {r} = OpLoad %uint64 {ptr}')
    return r


def _st_u64(ptr, val):
    emit(f'               OpStore {ptr} {val}')


def _atomic(name, ptr, val, cmpv=None):
    """emit one 64-bit atomic; returns result id (None for OpAtomicStore)."""
    scope = _u1          # Device
    sem = _u0            # None (relaxed) — matches glslang atomics
    if name == 'OpAtomicStore':
        emit(f'               OpAtomicStore {ptr} {scope} {sem} {val}')
        return None
    r = nid()
    if name == 'OpAtomicCompareExchange':
        emit(f' {r} = {name} %uint64 {ptr} {scope} {sem} {sem} {val} {cmpv}')
    elif val is None:
        emit(f' {r} = {name} %uint64 {ptr} {scope} {sem}')
    else:
        emit(f' {r} = {name} %uint64 {ptr} {scope} {sem} {val}')
    return r


def _idx_lane_plus(base):
    """SSA uint = lane + base (for dedicated slots base+lane)."""
    r = nid()
    emit(f' {r} = OpIAdd %uint %lane {uconst(base)}')
    return r


def _idx_lane_times(stride, add):
    """SSA uint = lane*stride + add (workgroup result slice base)."""
    r = nid()
    emit(f' {r} = OpIMul %uint %lane {uconst(stride)}')
    if add:
        r2 = nid()
        emit(f' {r2} = OpIAdd %uint {r} {uconst(add)}')
        return r2
    return r


def _cas_cmp(old0):
    """derive a deterministic CAS comparator from the slot's live value:
    even lanes cmp=old0 (hit -> writes val), odd lanes cmp=old0^1 (miss).
    old0 is a u64 SSA id holding the slot's current contents."""
    kx = nid()
    emit(f' {kx} = OpBitwiseXor %uint64 {old0} {u64const(1)}')
    par = nid()
    emit(f' {par} = OpBitwiseAnd %uint %lane {_u1}')
    cond = nid()
    emit(f' {cond} = OpINotEqual %bool {par} {_u0}')
    cmpv = nid()
    emit(f' {cmpv} = OpSelect %uint64 {cond} {kx} {old0}')
    return cmpv


# ============================ SSBO atomics ====================================
# commutative: all lanes contend on out[COMM_S_BASE + opidx]
for opidx, (opc, nm, j, iv) in enumerate(COMM):
    ptr = _ac('ptr_out_u64', 'out_var', uconst(COMM_S_BASE + opidx))
    val = ops[j] if j is not None else None
    _atomic(nm, ptr, val)

# non-commutative: dedicated slot per lane; capture old -> OLD_S log
for opidx, (opc, nm, j, needscmp, jinit) in enumerate(NONCOMM):
    eidx = _idx_lane_plus(NC_S_BASE + opidx * NLANE)
    ptr = _ac('ptr_out_u64', 'out_var', eidx)
    val = ops[j] if j is not None else None
    if opc == 227:                       # Load: no write, returns old
        old = _atomic(nm, ptr, None)
    elif opc == 228:                     # Store: no return
        _atomic(nm, ptr, val)
        old = None
    elif opc == 229:                     # Exchange
        old = _atomic(nm, ptr, val)
    else:                                # CAS: derive cmp from live slot
        old0 = _ld_u64(ptr)              # dedicated slot -> current init
        cmpv = _cas_cmp(old0)
        old = _atomic(nm, ptr, val, cmpv)
    if old is not None:
        lidx = _idx_lane_plus(OLD_S_BASE + opidx * NLANE)
        lptr = _ac('ptr_out_u64', 'out_var', lidx)
        _st_u64(lptr, old)

# ======================== Workgroup init + atomics ============================
# comm shared slots: every lane stores the SAME per-op constant -> the
# shared slot deterministically starts at that edge value.
for opidx, (opc, nm, j, iv) in enumerate(COMM):
    wptr = _ac('ptr_wg_u64', 'wg_var', uconst(opidx), member=False)          # wg[opidx]
    _st_u64(wptr, u64const(iv))

# dedicated slots: lane stores its own init operand ops[12..15]
for opidx, (opc, nm, j, needscmp, jinit) in enumerate(NONCOMM):
    eidx = _idx_lane_plus(WG_NCOMM_BASE + opidx * NLANE)
    wptr = _ac('ptr_wg_u64', 'wg_var', eidx, member=False)
    _st_u64(wptr, ops[jinit])

emit(f'               OpControlBarrier {_u2} {_u2} {_u264}')

# comm shared atomics (all lanes contend on wg[opidx])
for opidx, (opc, nm, j, iv) in enumerate(COMM):
    wptr = _ac('ptr_wg_u64', 'wg_var', uconst(opidx), member=False)
    val = ops[j] if j is not None else None
    _atomic(nm, wptr, val)

# non-comm dedicated atomics; capture old + new into the lane's out slice
for opidx, (opc, nm, j, needscmp, jinit) in enumerate(NONCOMM):
    eidx = _idx_lane_plus(WG_NCOMM_BASE + opidx * NLANE)
    wptr = _ac('ptr_wg_u64', 'wg_var', eidx, member=False)
    val = ops[j] if j is not None else None
    if opc == 227:
        old = _atomic(nm, wptr, None)
    elif opc == 228:
        _atomic(nm, wptr, val)
        old = None
    elif opc == 229:
        old = _atomic(nm, wptr, val)
    else:
        old0 = _ld_u64(wptr)
        cmpv = _cas_cmp(old0)
        old = _atomic(nm, wptr, val, cmpv)
    # lane result-slice base = WG_OUT_BASE + lane*WG_STRIDE
    base = _idx_lane_times(WG_STRIDE, WG_OUT_BASE)
    if old is not None:
        oi = nid()
        emit(f' {oi} = OpIAdd %uint {base} {uconst(opidx * 2)}')
        optr = _ac('ptr_out_u64', 'out_var', oi)
        _st_u64(optr, old)
    # new = current slot contents (dedicated -> this lane's RMW result)
    ni = nid()
    emit(f' {ni} = OpIAdd %uint {base} {uconst(opidx * 2 + 1)}')
    nptr = _ac('ptr_out_u64', 'out_var', ni)
    newv = _ld_u64(wptr)
    _st_u64(nptr, newv)

emit(f'               OpControlBarrier {_u2} {_u2} {_u264}')

# comm shared finals: every lane reads wg[opidx] and writes its own slice
for opidx, (opc, nm, j, iv) in enumerate(COMM):
    wptr = _ac('ptr_wg_u64', 'wg_var', uconst(opidx), member=False)
    fin = _ld_u64(wptr)
    base = _idx_lane_times(WG_STRIDE, WG_OUT_BASE)
    ci = nid()
    emit(f' {ci} = OpIAdd %uint {base} {uconst(8 + opidx)}')
    cptr = _ac('ptr_out_u64', 'out_var', ci)
    _st_u64(cptr, fin)

emit('               OpReturn')
emit('               OpFunctionEnd')

sys.stdout.write('\n'.join(lines) + '\n')
