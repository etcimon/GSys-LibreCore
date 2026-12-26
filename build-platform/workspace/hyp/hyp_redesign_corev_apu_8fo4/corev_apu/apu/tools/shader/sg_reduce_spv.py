#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Hand-assembled subgroup-reduce modules for the shwave corpus.

Each module is one workgroup of 8 lanes.  Lane i loads word i and
stores the subgroup Reduce of those eight words.  Float16 operands
are the low 16 bits of the loaded word; the committed result is the
narrowed half, not a 32-bit encoding of the bits.
"""
import os
import struct

HERE = os.path.dirname(os.path.abspath(__file__))
CORPUS = os.path.join(HERE, 'corpus')

# (name, family, op)
# family: f32, f16, i8, i16.  i8/i16 are 32-bit subgroup adds of the
# sign-extended register form shaderInt8 / shaderInt16 already use.
MODULES = [
    ('sg_f32_add', 'f32', 350),
    ('sg_f32_mul', 'f32', 352),
    ('sg_f32_min', 'f32', 355),
    ('sg_f32_max', 'f32', 358),
    ('sg_f16_add', 'f16', 350),
    ('sg_f16_mul', 'f16', 352),
    ('sg_f16_min', 'f16', 355),
    ('sg_f16_max', 'f16', 358),
    ('sg_i8_add', 'i8', 349),
    ('sg_i16_add', 'i16', 349),
]


def build(family, opc):
    """Return the SPIR-V word list."""
    words = []

    def op(opcode, *args):
        words.append(((len(args) + 1) << 16) | opcode)
        words.extend(int(a) & 0xFFFFFFFF for a in args)

    # ids
    void, fnty = 1, 2
    u32, i32, f32, f16 = 3, 4, 5, 6
    c0, cscope = 7, 8
    in_elem = {'f32': f32, 'f16': u32, 'i8': i32, 'i16': i32}[family]
    out_elem = {'f32': f32, 'f16': f16, 'i8': i32, 'i16': i32}[family]
    arr_in, blk_in, pblk_in, var_in = 9, 10, 11, 12
    arr_out, blk_out, pblk_out, var_out = 13, 14, 15, 16
    pel_in, pel_out = 17, 18
    pidx, vidx = 19, 20
    main, label = 21, 22
    # result ids inside the function
    id_idx, id_pin, id_val, id_red, id_pout = 23, 24, 25, 26, 27
    bound = 28

    header = [0x07230203, 0x00010300, 0, bound, 0]
    op(17, 1)
    op(17, 61)
    op(17, 63)
    if family == 'f16':
        op(17, 9)
    if family == 'i8':
        op(17, 39)
    if family == 'i16':
        op(17, 22)
    op(14, 0, 1)
    # "main\0"
    op(15, 5, main, 0x6E69616D, 0, vidx, var_in, var_out)
    op(16, main, 17, 8, 1, 1)
    # decorations before the runtime arrays so the scanner sees stride
    op(71, arr_in, 6, 4)                   # ArrayStride 4
    op(71, arr_out, 6, 4)
    op(72, blk_in, 0, 35, 0)               # Member Offset 0
    op(72, blk_out, 0, 35, 0)
    op(71, blk_in, 2)                      # Block
    op(71, blk_out, 2)
    op(71, var_in, 34, 0)                  # DescriptorSet 0
    op(71, var_in, 33, 0)                  # Binding 0
    op(71, var_out, 34, 0)
    op(71, var_out, 33, 1)
    op(71, vidx, 11, 29)                   # Builtin LocalInvocationIndex
    op(19, void)
    op(33, fnty, void)
    op(21, u32, 32, 0)
    op(21, i32, 32, 1)
    op(22, f32, 32)
    if family == 'f16':
        op(22, f16, 16)
    op(43, u32, c0, 0)                     # OpConstant
    op(43, u32, cscope, 3)                 # ScopeSubgroup
    op(29, arr_in, in_elem)
    op(30, blk_in, arr_in)
    op(32, pblk_in, 12, blk_in)            # StorageBuffer
    op(59, pblk_in, var_in, 12)
    op(29, arr_out, out_elem)
    op(30, blk_out, arr_out)
    op(32, pblk_out, 12, blk_out)
    op(59, pblk_out, var_out, 12)
    op(32, pel_in, 12, in_elem)
    op(32, pel_out, 12, out_elem)
    op(32, pidx, 1, u32)                   # Input uint
    op(59, pidx, vidx, 1)
    op(54, void, main, 0, fnty)
    op(248, label)
    op(61, u32, id_idx, vidx)              # load invocation index
    op(65, pel_in, id_pin, var_in, c0, id_idx)
    op(61, in_elem, id_val, id_pin)
    # result type, result, scope, Reduce, value
    op(opc, out_elem, id_red, cscope, 0, id_val)
    op(65, pel_out, id_pout, var_out, c0, id_idx)
    op(62, id_pout, id_red)
    op(253)
    op(56)
    return header + words


def build_mask():
    """f32 add where only invocations 1 and 2 take the reduce.

    Lane 0 is inactive at the GroupNonUniform op, so a retire that
    keeps the accumulator only in an active lane's t1 commits the
    add identity.  The else path stores 1.0, which is neither that
    identity nor the 2.0+3.0 fold.
    """
    words = []

    def op(opcode, *args):
        words.append(((len(args) + 1) << 16) | opcode)
        words.extend(int(a) & 0xFFFFFFFF for a in args)

    void, fnty = 1, 2
    u32, f32, bool_ty = 3, 5, 4
    c0, cscope, c1, c2, fone = 7, 8, 9, 10, 11
    arr_in, blk_in, pblk_in, var_in = 12, 13, 14, 15
    arr_out, blk_out, pblk_out, var_out = 16, 17, 18, 19
    pel_in, pel_out = 20, 21
    pidx, vidx = 22, 23
    main = 24
    lab_entry, lab_then, lab_else, lab_merge = 25, 26, 27, 28
    id_idx, id_pin, id_val = 29, 30, 31
    cmp1, cmp2, sel = 32, 33, 34
    id_red, id_pout, id_pelse = 35, 36, 37
    bound = 38

    header = [0x07230203, 0x00010300, 0, bound, 0]
    op(17, 1)
    op(17, 61)
    op(17, 63)
    op(14, 0, 1)
    op(15, 5, main, 0x6E69616D, 0, vidx, var_in, var_out)
    op(16, main, 17, 8, 1, 1)
    op(71, arr_in, 6, 4)
    op(71, arr_out, 6, 4)
    op(72, blk_in, 0, 35, 0)
    op(72, blk_out, 0, 35, 0)
    op(71, blk_in, 2)
    op(71, blk_out, 2)
    op(71, var_in, 34, 0)
    op(71, var_in, 33, 0)
    op(71, var_out, 34, 0)
    op(71, var_out, 33, 1)
    op(71, vidx, 11, 29)
    op(19, void)
    op(33, fnty, void)
    op(21, u32, 32, 0)
    op(22, f32, 32)
    op(20, bool_ty)
    op(43, u32, c0, 0)
    op(43, u32, cscope, 3)
    op(43, u32, c1, 1)
    op(43, u32, c2, 2)
    op(43, f32, fone, 0x3F800000)
    op(29, arr_in, f32)
    op(30, blk_in, arr_in)
    op(32, pblk_in, 12, blk_in)
    op(59, pblk_in, var_in, 12)
    op(29, arr_out, f32)
    op(30, blk_out, arr_out)
    op(32, pblk_out, 12, blk_out)
    op(59, pblk_out, var_out, 12)
    op(32, pel_in, 12, f32)
    op(32, pel_out, 12, f32)
    op(32, pidx, 1, u32)
    op(59, pidx, vidx, 1)
    op(54, void, main, 0, fnty)
    op(248, lab_entry)
    op(61, u32, id_idx, vidx)
    op(65, pel_in, id_pin, var_in, c0, id_idx)
    op(61, f32, id_val, id_pin)
    op(170, bool_ty, cmp1, id_idx, c1)
    op(170, bool_ty, cmp2, id_idx, c2)
    op(166, bool_ty, sel, cmp1, cmp2)
    op(247, lab_merge, 0)
    op(250, sel, lab_then, lab_else)
    op(248, lab_then)
    op(350, f32, id_red, cscope, 0, id_val)
    op(65, pel_out, id_pout, var_out, c0, id_idx)
    op(62, id_pout, id_red)
    op(249, lab_merge)
    op(248, lab_else)
    op(65, pel_out, id_pelse, var_out, c0, id_idx)
    op(62, id_pelse, fone)
    op(249, lab_merge)
    op(248, lab_merge)
    op(253)
    op(56)
    return header + words


# (name, family, op) — narrow-int forms.  i8n/i16n keep the proven i32
# SSBO layout but run the subgroup op on a REAL OpTypeInt 8/16 operand:
# the lane word is SConvert'ed down before the reduce and back up after,
# so the committed result exercises the extended-type path rather than
# the i32 register form sg_i8_add / sg_i16_add use.  Ops are the signed
# reduce set whose results provably stay canonical in the shared 32-bit
# register convention: IAdd on the bounded sg_lane_in sums and SMin/SMax
# (select an existing sign-extended operand).  IMul/UMin/UMax/bitwise are
# excluded — their high-bit wrap is exactly what a blind vector cannot
# pin down — and Logical* (362-364) need OpTypeBool operands, not int.
# The unsigned narrow forms and the permute family are the cohort pass.
NARROW_MODULES = [
    ('sg_i8_add_n',  'i8',  349),
    ('sg_i8_smin_n', 'i8',  353),
    ('sg_i8_smax_n', 'i8',  356),
    ('sg_i16_add_n',  'i16', 349),
    ('sg_i16_smin_n', 'i16', 353),
    ('sg_i16_smax_n', 'i16', 356),
    # Wrap/unsigned/bitwise reduces — the oracle (lavapipe) pins the
    # reference, so the earlier "blind vector" exclusion no longer
    # applies.  IMul is the interesting arm: the i8 product must wrap
    # before SConvert re-widens; UMin/UMax/Bitwise* preserve the
    # sign-extended canonical form by construction.
    ('sg_i8_imul_n', 'i8',  351),
    ('sg_i8_umin_n', 'i8',  354),
    ('sg_i8_umax_n', 'i8',  357),
    ('sg_i8_band_n', 'i8',  359),
    ('sg_i8_bor_n',  'i8',  360),
    ('sg_i8_bxor_n', 'i8',  361),
    ('sg_i16_imul_n', 'i16', 351),
    ('sg_i16_umin_n', 'i16', 354),
    ('sg_i16_umax_n', 'i16', 357),
    ('sg_i16_band_n', 'i16', 359),
    ('sg_i16_bor_n',  'i16', 360),
    ('sg_i16_bxor_n', 'i16', 361),
]

# Narrow permute forms — the GroupNonUniformBroadcast family has no Group
# Operation literal, so the operand list is scope, value[, id] (no reduce
# "0").  BroadcastFirst (338) takes scope+value only; Broadcast (337) adds
# a uint32 lane-index id, here the constant 5 so every lane stores lane
# 5's narrow value.  These exercise shaderSubgroupExtendedTypes on the
# permute path, which the reduce vectors do not reach.
NARROW_PERM_MODULES = [
    ('sg_i8_bfirst_n',  'i8',  338, None),
    ('sg_i8_bcast_n',   'i8',  337, 5),
    ('sg_i16_bfirst_n', 'i16', 338, None),
    ('sg_i16_bcast_n',  'i16', 337, 5),
    # RotateKHR (4431): lane l <- lane[(l+delta)&7]; constant delta=3
    # gives a real wrap-around rotation.  Needs capability 6026.
    ('sg_i8_rot_n',     'i8',  4431, 3),
    ('sg_i16_rot_n',    'i16', 4431, 3),
    # Shuffle family — constant lane selector 3 keeps each vector
    # deterministic while exercising the per-lane-id operand path on a
    # real OpTypeInt 8/16 value: Shuffle(345)/Xor(346) ride cap 65,
    # Up(347)/Down(348) ride cap 66.
    ('sg_i8_shuf_n',    'i8',  345, 3),
    ('sg_i8_shufxor_n', 'i8',  346, 3),
    ('sg_i8_shup_n',    'i8',  347, 3),
    ('sg_i8_shdown_n',  'i8',  348, 3),
    ('sg_i16_shuf_n',   'i16', 345, 3),
    ('sg_i16_shufxor_n','i16', 346, 3),
    ('sg_i16_shup_n',   'i16', 347, 3),
    ('sg_i16_shdown_n', 'i16', 348, 3),
]


def build_narrow(family, opc):
    """sg_reduce build() variant whose subgroup op runs on a real
    OpTypeInt 8/16.  i32 SSBO in/out is unchanged; a pair of OpSConvert
    brackets the reduce so the operand/result ids are narrow-typed."""
    words = []

    def op(opcode, *args):
        words.append(((len(args) + 1) << 16) | opcode)
        words.extend(int(a) & 0xFFFFFFFF for a in args)

    nbits = 8 if family == 'i8' else 16
    # UMin/UMax require an unsigned integer operand type (spirv-val);
    # conversions then ride OpUConvert (113, zero-extend) instead of
    # OpSConvert (114, sign-extend).
    uns = opc in (354, 357)
    cvop = 113 if uns else 114
    # ids
    void, fnty = 1, 2
    u32, i32, narrow = 3, 4, 6
    c0, cscope = 7, 8
    # UMin/UMax store through an unsigned out_elem: UConvert's result
    # type must be unsigned, and u32->i32 would need a bitcast the i32
    # SSBO layout does not require (the buffer is raw words either way).
    in_elem, out_elem = i32, (u32 if uns else i32)
    arr_in, blk_in, pblk_in, var_in = 9, 10, 11, 12
    arr_out, blk_out, pblk_out, var_out = 13, 14, 15, 16
    pel_in, pel_out = 17, 18
    pidx, vidx = 19, 20
    main, label = 21, 22
    # result ids inside the function
    id_idx, id_pin, id_val = 23, 24, 25
    id_val_n, id_red, id_back, id_pout = 26, 27, 28, 29
    bound = 30

    # StorageBuffer variables in the entry interface require SPIR-V 1.4.
    header = [0x07230203, 0x00010400, 0, bound, 0]
    op(17, 1)
    op(17, 61)
    op(17, 63)
    op(17, 39 if family == 'i8' else 22)      # Int8 / Int16 capability
    op(14, 0, 1)
    # "main\0"
    op(15, 5, main, 0x6E69616D, 0, vidx, var_in, var_out)
    op(16, main, 17, 8, 1, 1)
    op(71, arr_in, 6, 4)                   # ArrayStride 4
    op(71, arr_out, 6, 4)
    op(72, blk_in, 0, 35, 0)               # Member Offset 0
    op(72, blk_out, 0, 35, 0)
    op(71, blk_in, 2)                      # Block
    op(71, blk_out, 2)
    op(71, var_in, 34, 0)                  # DescriptorSet 0
    op(71, var_in, 33, 0)                  # Binding 0
    op(71, var_out, 34, 0)
    op(71, var_out, 33, 1)
    op(71, vidx, 11, 29)                   # Builtin LocalInvocationIndex
    op(19, void)
    op(33, fnty, void)
    op(21, u32, 32, 0)
    op(21, i32, 32, 1)
    op(21, narrow, nbits, 0 if uns else 1)  # OpTypeInt nbits (unsigned for UMin/UMax)
    op(43, u32, c0, 0)                     # OpConstant
    op(43, u32, cscope, 3)                 # ScopeSubgroup
    op(29, arr_in, in_elem)
    op(30, blk_in, arr_in)
    op(32, pblk_in, 12, blk_in)            # StorageBuffer
    op(59, pblk_in, var_in, 12)
    op(29, arr_out, out_elem)
    op(30, blk_out, arr_out)
    op(32, pblk_out, 12, blk_out)
    op(59, pblk_out, var_out, 12)
    op(32, pel_in, 12, in_elem)
    op(32, pel_out, 12, out_elem)
    op(32, pidx, 1, u32)                   # Input uint
    op(59, pidx, vidx, 1)
    op(54, void, main, 0, fnty)
    op(248, label)
    op(61, u32, id_idx, vidx)              # load invocation index
    op(65, pel_in, id_pin, var_in, c0, id_idx)
    op(61, in_elem, id_val, id_pin)        # i32 lane word (sign-ext narrow)
    op(cvop, narrow, id_val_n, id_val)     # Convert i32 -> OpTypeInt nbits
    # result type, result, scope, Reduce, value — operand is narrow-typed
    op(opc, narrow, id_red, cscope, 0, id_val_n)
    op(cvop, out_elem, id_back, id_red)  # Convert narrow -> out_elem
    op(65, pel_out, id_pout, var_out, c0, id_idx)
    op(62, id_pout, id_back)
    op(253)
    op(56)
    return header + words


def build_perm_narrow(family, opc, lane_id):
    """sg_reduce_spv.build_narrow() variant for the Broadcast family.

    Same i32 SSBO in/out and SConvert bracket as build_narrow, but the
    subgroup op is a permute: OpGroupNonUniformBroadcastFirst (338,
    scope+value) or OpGroupNonUniformBroadcast (337, scope+value+id).  The
    narrow-typed value operand/result id is what exercises
    shaderSubgroupExtendedTypes on the permute path."""
    words = []

    def op(opcode, *args):
        words.append(((len(args) + 1) << 16) | opcode)
        words.extend(int(a) & 0xFFFFFFFF for a in args)

    nbits = 8 if family == 'i8' else 16
    # ids
    void, fnty = 1, 2
    u32, i32, narrow = 3, 4, 6
    c0, cscope = 7, 8
    c_lane = 9 if lane_id is not None else 0
    in_elem, out_elem = i32, i32
    arr_in, blk_in, pblk_in, var_in = 10, 11, 12, 13
    arr_out, blk_out, pblk_out, var_out = 14, 15, 16, 17
    pel_in, pel_out = 18, 19
    pidx, vidx = 20, 21
    main, label = 22, 23
    # result ids inside the function
    id_idx, id_pin, id_val = 24, 25, 26
    id_val_n, id_res, id_back, id_pout = 27, 28, 29, 30
    bound = 31

    header = [0x07230203, 0x00010400, 0, bound, 0]
    op(17, 1)
    op(17, 61)                               # GroupNonUniform
    op(17, 63)                               # GroupNonUniformArithmetic
    # Capability per permute opcode (SPIR-V spec): Broadcast family rides
    # GroupNonUniformBallot(64); Shuffle/ShuffleXor ride
    # GroupNonUniformShuffle(65); ShuffleUp/Down ride
    # GroupNonUniformShuffleRelative(66); RotateKHR rides
    # GroupNonUniformRotateKHR(6026) plus the SPV_KHR_subgroup_rotate
    # extension spirv-val requires for it.
    _PERM_CAP = {337: 64, 338: 64, 345: 65, 346: 65, 347: 66, 348: 66,
                 4431: 6026}
    op(17, _PERM_CAP.get(opc, 64))
    op(17, 39 if family == 'i8' else 22)      # Int8 / Int16 capability
    if opc == 4431:
        ext = b'SPV_KHR_subgroup_rotate\x00'
        ext += b'\x00' * ((-len(ext)) % 4)
        op(10, *struct.unpack('<%dI' % (len(ext) // 4), ext))
    op(14, 0, 1)
    # "main\0"
    op(15, 5, main, 0x6E69616D, 0, vidx, var_in, var_out)
    op(16, main, 17, 8, 1, 1)
    op(71, arr_in, 6, 4)                   # ArrayStride 4
    op(71, arr_out, 6, 4)
    op(72, blk_in, 0, 35, 0)               # Member Offset 0
    op(72, blk_out, 0, 35, 0)
    op(71, blk_in, 2)                      # Block
    op(71, blk_out, 2)
    op(71, var_in, 34, 0)                  # DescriptorSet 0
    op(71, var_in, 33, 0)                  # Binding 0
    op(71, var_out, 34, 0)
    op(71, var_out, 33, 1)
    op(71, vidx, 11, 29)                   # Builtin LocalInvocationIndex
    op(19, void)
    op(33, fnty, void)
    op(21, u32, 32, 0)
    op(21, i32, 32, 1)
    op(21, narrow, nbits, 1)               # OpTypeInt nbits, signed
    op(43, u32, c0, 0)                     # OpConstant
    op(43, u32, cscope, 3)                 # ScopeSubgroup
    if lane_id is not None:
        op(43, u32, c_lane, lane_id)       # broadcast source lane
    op(29, arr_in, in_elem)
    op(30, blk_in, arr_in)
    op(32, pblk_in, 12, blk_in)            # StorageBuffer
    op(59, pblk_in, var_in, 12)
    op(29, arr_out, out_elem)
    op(30, blk_out, arr_out)
    op(32, pblk_out, 12, blk_out)
    op(59, pblk_out, var_out, 12)
    op(32, pel_in, 12, in_elem)
    op(32, pel_out, 12, out_elem)
    op(32, pidx, 1, u32)                   # Input uint
    op(59, pidx, vidx, 1)
    op(54, void, main, 0, fnty)
    op(248, label)
    op(61, u32, id_idx, vidx)              # load invocation index
    op(65, pel_in, id_pin, var_in, c0, id_idx)
    op(61, in_elem, id_val, id_pin)        # i32 lane word (sign-ext narrow)
    op(114, narrow, id_val_n, id_val)      # SConvert i32 -> OpTypeInt nbits
    # Broadcast: rty, rid, scope, value[, id] — operand is narrow-typed
    if lane_id is None:
        op(opc, narrow, id_res, cscope, id_val_n)
    else:
        op(opc, narrow, id_res, cscope, id_val_n, c_lane)
    op(114, i32, id_back, id_res)         # SConvert narrow -> i32
    op(65, pel_out, id_pout, var_out, c0, id_idx)
    op(62, id_pout, id_back)
    op(253)
    op(56)
    return header + words


def write_all():
    os.makedirs(CORPUS, exist_ok=True)
    for name, family, opc in MODULES:
        data = b''.join(struct.pack('<I', x) for x in build(family, opc))
        path = os.path.join(CORPUS, name + '.spv')
        open(path, 'wb').write(data)
        print(path, len(data) // 4)
    for name, family, opc in NARROW_MODULES:
        data = b''.join(struct.pack('<I', x) for x in build_narrow(family, opc))
        path = os.path.join(CORPUS, name + '.spv')
        open(path, 'wb').write(data)
        print(path, len(data) // 4)
    for name, family, opc, lane_id in NARROW_PERM_MODULES:
        data = b''.join(struct.pack('<I', x)
                        for x in build_perm_narrow(family, opc, lane_id))
        path = os.path.join(CORPUS, name + '.spv')
        open(path, 'wb').write(data)
        print(path, len(data) // 4)
    data = b''.join(struct.pack('<I', x) for x in build_mask())
    path = os.path.join(CORPUS, 'sg_f32_add_mask.spv')
    open(path, 'wb').write(data)
    print(path, len(data) // 4)


if __name__ == '__main__':
    write_all()
