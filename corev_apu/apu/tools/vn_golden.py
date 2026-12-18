#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""vn_golden.py — golden Venus-wire encoder + VnDec ROM simulator.

Encodes a Vulkan command exactly like Mesa's generated vn_encode_vk* driver
code (venus-protocol wire format 1), simulates the generated
APU_VN_DEC_ROM micro-program over the stream, and emits the expected
`apu_vn_op_t` record the RTL must produce.

Modes:
  --selftest            encode+decode round-trip for every command in the set
  --vectors NAME SEED   emit verif/tb/apu/vn_vectors/NAME.hex / .exp
  --print NAME          encode one random instance and dump the record

Record layout (what the RTL writes back, one .exp line per command):
  fields are hex words separated by spaces:
    type flags reply_prog fault | q0..q7 | imm0..imm15 | cnt0..cnt3
    | blob0_off blob0_words blob1_off blob1_words | pres | chain entries
      (stype.mpc pairs, '-' if none) | obj_kind
"""

import argparse
import collections
import math
import os
import random
import struct
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
# vn_specialization imports shader.spirv_scan, which imports sh_opcodes
# by bare name: the shader directory must be on the path before it.
sys.path.insert(0, str(Path(__file__).resolve().parent / 'shader'))
import gen_vn_tables as G   # noqa: E402
from vn_layout import (descriptor_bindings, descriptor_rows,  # noqa: E402
                       descriptor_row_words, binding_seq)
from vn_model import ApertureState, ObjectTable, PAY_CHUNK, PayloadMemory  # noqa: E402
from vn_image_operands import ImageSource, capture_source, immutable_source  # noqa: E402
from vn_specialization import specialize  # noqa: E402

import vkxml               # noqa: E402  (added to sys.path by gen_vn_tables)
import vn_protocol         # noqa: E402

REPO = G.REPO
# APU_VN_VEC_DIR redirects every generated file (the freshness check
# regenerates into a scratch directory and compares); inputs are
# never read from this directory.
VEC_DIR = (Path(os.environ['APU_VN_VEC_DIR']) if os.environ.get('APU_VN_VEC_DIR')
           else REPO / 'verif' / 'tb' / 'apu' / 'vn_vectors')

# fault codes reported in the record's `fault` field (apu_vn_fault_e)
FAULT = {'NONE': 0, 'UNKNOWN_TYPE': 1, 'STYPE': 2, 'PNEXT': 3, 'FLAGS': 4,
         'BOUND': 5, 'HANDLE_ZERO': 6, 'LOOP': 7, 'ROM': 8}

# fixed-width .exp record: 77 record words + 512-word payload region,
# layout documented in g6lc_apu_vn_tables.md
# ("`.exp` expected-record format")
EXP_WORDS = 77
EXP_PAY = 512


class Enc:
    """Golden wire encoder (Mesa vn_encode_* semantics)."""

    def __init__(self, model):
        self.m = model
        self.buf = bytearray()
        self.seg = []       # (word_index, member path) for diagnostics

    def u32(self, v):
        self.buf += struct.pack('<I', v & 0xFFFFFFFF)

    def u64(self, v):
        self.buf += struct.pack('<Q', v & 0xFFFFFFFFFFFFFFFF)

    def words(self):
        assert len(self.buf) % 4 == 0
        return list(struct.unpack('<%dI' % (len(self.buf) // 4), self.buf))

    # ---- type-level primitives ---------------------------------------------

    def scalar(self, base, val):
        n = self.m.scalar_bytes(base)
        if n == 8:
            self.u64(val if val is not None else 0)
        elif n == 4:
            self.u32(val if val is not None else 0)
        elif n == 1:
            b = bytes(val) if isinstance(val, (bytes, bytearray)) else \
                bytes([val or 0])
            pad = (4 - len(b) % 4) % 4
            self.buf += b + b'\0' * pad
        elif n == 2:
            self.buf += struct.pack('<H', val or 0) + b'\0\0'
        else:
            raise ValueError('scalar size %d' % n)

    def struct(self, ty, obj, partial, path=''):
        """Full or partial struct body; obj is a dict member->value."""
        if obj is None:
            obj = {}
        if ty.category == vkxml.VkType.UNION:
            tag = vn_protocol.Gen.UNION_DEFAULT_TAGS[ty.name]
            # Mesa emits the u32 default-tag word before the member
            self.u32(tag)
            var = ty.variables[tag]
            self.member(ty, var, obj.get(var.name), partial,
                        path + ty.name + '.')
            return
        for var in ty.variables:
            if var.name == 'sType' and ty.s_type:
                self.u32(self.m.stype_values[ty.s_type])
                continue
            if var.is_p_next():
                self.pnext(obj.get('pNext', []), partial,
                           path + ty.name + '.')
                continue
            if partial:
                mode = self.m.partial_emit(ty, var)
                if mode is None:
                    continue
                self.member(ty, var, obj.get(var.name), mode == 'partial',
                            path + ty.name + '.')
                continue
            self.member(ty, var, obj.get(var.name), partial,
                        path + ty.name + '.')

    def pnext(self, chain, partial=False, path=''):
        """chain: list of dicts {'sType': type-name-or-int, ...members};
        chained node bodies follow the parent's partial/full variant."""
        chain = chain or []
        for node in chain:
            self.u64(1)
            st = node.get('sType')
            if isinstance(st, str) and st.startswith('VK_'):
                self.u32(self.m.stype_values[st])
            else:
                self.u32(self.m.stype_values[node['_ty'].s_type])
        self.u64(0)
        for node in reversed(chain):
            # Mesa _pnext emits headers forward then node bodies in
            # reverse order; a node's own pNext is the chain
            # continuation, not part of its body
            ty = node['_ty']
            for var in ty.variables:
                if var.name in ('sType', 'pNext'):
                    continue
                if partial:
                    mode = self.m.partial_emit(ty, var)
                    if mode is None:
                        continue
                    self.member(ty, var, node.get(var.name),
                                mode == 'partial', path)
                    continue
                self.member(ty, var, node.get(var.name), partial, path)

    def member(self, parent, var, val, partial, path=''):
        self.seg.append((len(self.buf) // 4, path + var.name))
        base = var.ty.base
        cat = base.category
        if var.is_dynamic_array() or var.is_blob():
            elems = val or []
            if cat == vkxml.VkType.DEFAULT and base.name == 'char' and \
                    var.ty.indirection_depth() >= 2:
                # array of C strings: count = strlen+1 (includes NUL)
                self.u64(len(elems))
                for s in elems:
                    b = s.encode() if isinstance(s, str) else bytes(s)
                    self.u64(len(b) + 1)
                    self.scalar(base, b + b'\0')
                return
            if var.is_blob():
                # void* blob: count is a BYTE count (e.g. pData/dataSize);
                # an out blob (vkGetQueryPoolResults::pData) sends the
                # count only, no payload
                if isinstance(elems, str):
                    elems = elems.encode()
                elif not isinstance(elems, (bytes, bytearray)):
                    elems = bytes(elems)
                self.u64(len(elems))
                if 'var_out' in var.attrs:
                    return
                pad = (4 - len(elems) % 4) % 4
                self.buf += bytes(elems) + b'\0' * pad
                return
            if var.has_c_string() or cat in (
                    vkxml.VkType.DEFAULT, vkxml.VkType.BASETYPE,
                    vkxml.VkType.ENUM, vkxml.VkType.BITMASK,
                    vkxml.VkType.HANDLE):
                if isinstance(elems, str):
                    elems = elems.encode()
                if isinstance(elems, (bytes, bytearray)):
                    # C string: count = strlen+1, payload includes NUL
                    if var.has_c_string() and base.name == 'char':
                        self.u64(len(elems) + 1)
                        self.scalar(base, bytes(elems) + b'\0')
                    else:
                        self.u64(len(elems))
                        self.scalar(base, elems)
                else:
                    self.u64(len(elems))
                    for e in elems:
                        self.scalar(base, e)
                return
            # struct/union array
            self.u64(len(elems))
            epartial = 'var_out' in var.attrs or partial
            for e in elems:
                self.struct(base, e, epartial, path + var.name + '.')
            return
        if var.ty.is_static_array():
            dim_s = var.ty.static_array_size()
            try:
                dim = int(str(dim_s), 0)
            except ValueError:
                dim = self.m.const_int(dim_s)
            # every static array is preceded by vn_encode_array_size(dim)
            self.u64(dim)
            if self.m.scalar_bytes(base) == 1:
                # byte arrays are packed (vn_encode_char_array): dim
                # bytes padded to 4, no per-element words
                if isinstance(val, str):
                    raw = val.encode()
                elif isinstance(val, (bytes, bytearray)):
                    raw = bytes(val)
                elif isinstance(val, (list, tuple)):
                    raw = bytes(v & 0xFF for v in val)
                else:
                    raw = b''
                raw = (raw + b'\0' * dim)[:dim]
                pad = (4 - dim % 4) % 4
                self.buf += raw + b'\0' * pad
                return
            seq = val if isinstance(val, (list, tuple)) else [val] * dim
            seq = (list(seq) + [0] * dim)[:dim]
            for x in seq:
                if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                    self.struct(base, x if isinstance(x, dict) else {},
                                partial, path + var.name + '.')
                else:
                    self.scalar(base, x)
            return
        if var.ty.is_pointer():
            out = 'var_out' in var.attrs
            inout = out and 'var_in' in var.attrs
            if val is None:
                self.u64(0)
                return
            self.u64(1)
            if not self.m.gen.is_serializable(base):
                return                       # presence only (e.g. pAllocator)
            if cat == vkxml.VkType.HANDLE:
                self.u64(val if isinstance(val, int) else 0)
            elif cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                self.struct(base, val, (out and not inout) or partial,
                            path + var.name + '.')
            elif inout or not out:
                # in/out scalar (e.g. pPhysicalDeviceCount): value follows
                # the presence word; a pure-out scalar is presence only
                self.scalar(base, val)
            return
        if cat == vkxml.VkType.HANDLE:
            self.u64(val or 0)
            return
        if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
            self.struct(base, val, partial, path + var.name + '.')
            return
        self.scalar(base, val)

    def command(self, ty, args):
        args = args or {}
        self.buf = bytearray()
        self.seg = [(0, ty.name + '.$header')]
        self.u32(self.m.enum_int('VkCommandTypeEXT', ty.attrs['c_type']))
        self.u32(args.get('_flags', 0))
        for var in ty.variables:
            self.member(ty, var, args.get(var.name), False,
                        ty.name + '.')
        return self.words()


# ---------------------------------------------------------------------------
# decode-ROM simulation
# ---------------------------------------------------------------------------

class Reader:
    def __init__(self, words):
        self.words = words
        self.pos = 0

    def rd32(self):
        if self.pos >= len(self.words):
            raise FaultErr(FAULT['BOUND'], self.pos, 0)
        w = self.words[self.pos]
        self.pos += 1
        return w

    def rd64(self):
        return self.rd32() | (self.rd32() << 32)

    def skip(self, n):
        if self.pos + n > len(self.words):
            raise FaultErr(FAULT['BOUND'], self.pos, 0)
        self.pos += n


class Sim:
    def __init__(self, model, asm):
        self.m = model
        self.asm = asm
        self.chain = asm['chain']
        self.trace = None      # if a list: records (mpc, op, startpos)

    def chain_lookup(self, tbl_off, stype):
        i = tbl_off
        while self.chain[i] != 0:
            if (self.chain[i] & 0xFFFFFFFF) == stype:
                return (self.chain[i] >> 32) & 0xFFFF, i
            i += 1
        return None, None

    def run(self, words, want_trace=False):
        rec = {'type': None, 'flags': None, 'reply_prog': 0,
               'fault': FAULT['NONE'], 'fault_word': 0, 'fault_val': 0,
               'words': 0, 'fault_mpc': -1,
               'q': [0] * 8, 'kind': [0] * 8, 'role': [0] * 8, 'qv': 0,
               'imm': [0] * 16, 'immv': 0, 'cnt': [0] * 4,
               'blob': [(0, 0), (0, 0)], 'pres': [0] * 8,
               'chain': [], 'obj_kind': 0, 'pay': []}
        if want_trace:
            self.trace = []
        else:
            self.trace = None
        if len(words) < 2:
            rec['fault'] = FAULT['BOUND']
            rec['fault_word'] = len(words)
            rec['words'] = len(words)
            return rec
        rec['type'] = words[0]
        rec['flags'] = words[1]
        entry = self.asm['dec_entry'].get(rec['type'])
        if entry is None:
            rec['fault'] = FAULT['UNKNOWN_TYPE']
            rec['fault_val'] = rec['type']
            rec['words'] = 2
            return rec
        r = Reader(words)
        r.pos = 2
        loops = []          # [remaining, body_mpc]
        try:
            self.exec_prog(entry, rec, r, loops)
        except FaultErr as e:
            rec['fault'] = e.code
            rec['fault_word'] = e.word
            rec['fault_val'] = e.val
            rec['fault_mpc'] = e.mpc
            rec['words'] = r.pos
            return rec
        except IndexError:
            rec['fault'] = FAULT['ROM']
            rec['words'] = r.pos
            return rec
        rec['words'] = r.pos
        return rec

    def exec_prog(self, mpc, rec, r, loops):
        """Execute a micro-program until END (command) or RET (chain body)."""
        dec = self.asm['dec_ops']
        while True:
            if mpc >= len(dec):
                raise FaultErr(FAULT['ROM'], r.pos, mpc)
            op, a, b, note, keep = dec[mpc]
            if self.trace is not None:
                self.trace.append((mpc, op, r.pos))
            cur = mpc
            mpc += 1
            if op == 'END':
                rec['reply_prog'] = a
                return
            if op == 'RET':
                return
            if op == 'PNEXT':
                bodies = []
                while True:
                    pr = r.rd64()
                    if pr == 0:
                        break
                    st = r.rd32()
                    target, idx = self.chain_lookup(b, st)
                    if target is None:
                        raise FaultErr(FAULT['PNEXT'], r.pos - 1, st)
                    if len(rec['chain']) >= G.MAX_CHAIN:
                        raise FaultErr(FAULT['BOUND'], r.pos - 1, st)
                    rec['chain'].append((st, idx))
                    bodies.append(target)
                for t in reversed(bodies):
                    self.exec_prog(t, rec, r, loops)
                continue
            if op == 'ARRAY':
                cnt = r.rd64()
                bound = self.m.arr_meta[b]
                if cnt > bound:
                    raise FaultErr(FAULT['BOUND'], r.pos - 2,
                                   cnt & 0xFFFFFFFF)
                rec['cnt'][a] = cnt
                if keep:
                    # §7b: KEEP on ARRAY stages the element count so a
                    # possibly-absent struct array is visible to the
                    # staged-payload parse (pViewports/pScissors).
                    rec['pay'].append(cnt & 0xFFFFFFFF)
                if cnt == 0:
                    # skip the element program: scan to matching ENDARR
                    depth = 1
                    while depth:
                        if mpc >= len(dec):
                            raise FaultErr(FAULT['ROM'], r.pos, mpc)
                        o2 = dec[mpc][0]
                        if o2 == 'ARRAY':
                            depth += 1
                        elif o2 == 'ENDARR':
                            depth -= 1
                        mpc += 1
                else:
                    if len(loops) >= G.MAX_LOOP_DEPTH:
                        raise FaultErr(FAULT['LOOP'], r.pos - 2, cnt)
                    loops.append([cnt, mpc])
                continue
            if op == 'ENDARR':
                if not loops:
                    raise FaultErr(FAULT['ROM'], r.pos, cur)
                cnt, body = loops[-1]
                cnt -= 1
                if cnt > 0:
                    loops[-1][0] = cnt
                    mpc = body
                else:
                    loops.pop()
                continue
            mpc = self.exec_simple(op, a, b, rec, r, cur, mpc, keep)

    def exec_simple(self, op, a, b, rec, r, cur, mpc, keep=0):
        # §7b: a[7] is the KEEP bit on U32/U64/HANDLE/BLOB/PTR; the slot
        # field is a[6:0] and the discard marker is 0x7F.
        a7 = a & 0x7F
        if op == 'U32':
            w = r.rd32()
            if a7 != G.DISCARD7:
                rec['imm'][a7] = w
                rec['immv'] |= 1 << a7
            if keep:
                rec['pay'].append(w)
        elif op == 'U64':
            w = r.rd64()
            if a7 != G.DISCARD7:
                rec['q'][a7] = w
                rec['qv'] |= 1 << a7
            if keep:
                rec['pay'] += [w & 0xFFFFFFFF, (w >> 32) & 0xFFFFFFFF]
        elif op == 'HANDLE':
            w = r.rd64()
            slot = (a7 >> 3) & 0x1F
            role = a7 & 7
            if w == 0 and role not in (G.ROLES['NEW'], G.ROLES['OPTIONAL']):
                raise FaultErr(FAULT['HANDLE_ZERO'], r.pos - 2, w)
            if slot != G.DISCARD7:
                rec['q'][slot] = w
                rec['kind'][slot] = b
                rec['role'][slot] = role
                rec['qv'] |= 1 << slot
            if keep:
                rec['pay'] += [w & 0xFFFFFFFF, (w >> 32) & 0xFFFFFFFF]
        elif op == 'PTR':
            w = r.rd64()
            if a7 != G.DISCARD7:
                rec['pres'][a7] = 1 if w else 0
            if keep:
                rec['pay'].append(1 if w else 0)
            if not w:
                mpc += b
        elif op == 'STYPE':
            w = r.rd32()
            if w != self.m.consts[b]:
                raise FaultErr(FAULT['STYPE'], r.pos - 1, w)
        elif op == 'BLOB':
            cnt = r.rd64()
            meta = self.m.blob_meta[b]
            eb, maxw = meta & 0xFF, (meta >> 8) & 0xFFFFFF
            wn = (cnt * eb + 3) // 4
            if wn > maxw:
                raise FaultErr(FAULT['BOUND'], r.pos - 2, cnt & 0xFFFFFFFF)
            if r.pos + wn > len(r.words):
                raise FaultErr(FAULT['BOUND'], r.pos, cnt & 0xFFFFFFFF)
            rec['blob'][a7] = (r.pos, min(wn, 0x1FFFF))
            if keep:
                rec['pay'] += r.words[r.pos:r.pos + wn]
            r.pos += wn
        elif op == 'FLAGS':
            w = r.rd32()
            if w & ~self.m.consts[b] & 0xFFFFFFFF:
                raise FaultErr(FAULT['FLAGS'], r.pos - 1, w)
            if a != G.DISCARD:
                rec['imm'][a] = w
                rec['immv'] |= 1 << a
        elif op == 'SKIPW':
            r.skip(b)
        elif op == 'CHECK':
            w = r.rd32()
            if w != self.m.consts[b]:
                raise FaultErr(FAULT['STYPE'], r.pos - 1, w)
            if a != G.DISCARD:
                rec['imm'][a] = w
                rec['immv'] |= 1 << a
        elif op == 'OBJ':
            rec['obj_kind'] = b
        else:
            raise FaultErr(FAULT['ROM'], r.pos, cur)
        return mpc


class FaultErr(Exception):
    def __init__(self, code, word=0, val=0, mpc=-1):
        super().__init__(code)
        self.code = code
        self.word = word
        self.val = val
        self.mpc = mpc


class ExecCursor:
    """Sequential EXEC word source for run_reply (4b)."""

    def __init__(self, words):
        self.w = words
        self.pos = 0

    def __call__(self, mpc, n, op, a, b, note):
        ws = self.w[self.pos:self.pos + n]
        self.pos += n
        return ws


class ReplySim:
    """Golden reply builder: executes APU_VN_REPLY_ROM per design doc 4b
    given (decoded op record, VkResult, exec-word source)."""

    def __init__(self, model, asm):
        self.m = model
        self.asm = asm
        self.chain = asm['chain']
        self.rep = asm['rep']

    def rep_entry(self, rid):
        return self.asm['rep_entry'][rid]

    def chain_lookup(self, tbl_off, stype):
        i = tbl_off
        while self.chain[i] != 0:
            if (self.chain[i] & 0xFFFFFFFF) == stype:
                return (self.chain[i] >> 32) & 0xFFFF, i
            i += 1
        return None, None

    def run(self, cs_words, rec, result, exec_src, null_mask=None):
        """-> reply word list.  exec_src(mpc, n, op, a, b, note) -> n words.
        Returns [] for a faulted decode or a command with no reply."""
        if rec['fault'] or not rec['reply_prog']:
            return []
        null_mask = null_mask or set()
        out = []
        cpos = [0]          # rec['chain'] cursor

        _tr = bool(__import__('os').environ.get('VN_REPLY_TRACE'))
        if _tr:
            print('=== reply type=%s result=%08x reply_prog=%s ==='
                  % (rec.get('type'), result & 0xFFFFFFFF,
                     rec.get('reply_prog')))

        def u32(v):
            out.append(v & 0xFFFFFFFF)
            if _tr:
                print('    emit32 %08x' % (v & 0xFFFFFFFF))

        def u64(v):
            out.extend([v & 0xFFFFFFFF, (v >> 32) & 0xFFFFFFFF])
            if _tr:
                print('    emit64 %016x' % (v & 0xFFFFFFFFFFFFFFFF))

        def run_prog(mpc):
            while True:
                op, a, b, note = self.rep[mpc]
                mpc += 1
                if _tr:
                    print('  mpc=%d op=%s a=%s b=%s note=%s'
                          % (mpc - 1, op, a, b, note))
                if op in ('REND', 'RRET'):
                    return
                if op == 'RTYPE':
                    u32(rec['type'])
                elif op == 'RRESULT':
                    u32(result)
                elif op in ('RU32', 'RU64'):
                    if a == G.SRC['IMM']:
                        v = rec['imm'][b]
                    elif a == G.SRC['Q']:
                        v = rec['q'][b]
                    elif a == G.SRC['CNT']:
                        v = rec['cnt'][b]
                    elif a == G.SRC['CONST']:
                        v = self.m.consts[b]
                    else:
                        ws = exec_src(mpc - 1,
                                      2 if op == 'RU64' else 1,
                                      op, a, b, note)
                        v = ws[0] | ((ws[1] << 32) if len(ws) > 1 else 0)
                    if op == 'RU32':
                        u32(v)
                    else:
                        u64(v)
                elif op == 'RHANDLE':
                    u64(rec['q'][a])
                elif op == 'RPTR':
                    emit = 1 if rec['pres'][a] else 0
                    u64(emit)
                    if not emit:
                        mpc += b
                elif op == 'RCONST':
                    idx = b & 0xFFFF
                    n = (b >> 16) & 0xFFFF
                    out.extend(self.m.profile_words_pool[idx:idx + n])
                elif op == 'RCHAIN':
                    # headers forward, bodies in reverse order: emit the
                    # next recorded node's header then run its body,
                    # whose own RCHAIN continues the chain; the last
                    # body emits the u64(0) terminator.  op.chain[] is a
                    # flat record of every PNEXT node in the command --
                    # request-side nodes too -- so nodes whose sType is
                    # not in this reply table are skipped (Mesa echoes
                    # only the out-struct's declared chain).
                    tgt = None
                    while cpos[0] < len(rec['chain']):
                        st, _idx = rec['chain'][cpos[0]]
                        cpos[0] += 1
                        tgt, _ = self.chain_lookup(b, st)
                        if tgt is not None:
                            break
                    if tgt is None:
                        u64(0)
                    else:
                        u64(1)
                        u32(st)
                        run_prog(tgt)
                elif op == 'RBLOB':
                    off, wn = rec['blob'][a]
                    cnt = cs_words[off - 2] | (cs_words[off - 1] << 32)
                    u64(cnt)
                    # §7b/5a-ii: rep_null_mask zeroes each masked
                    # element's two id words (VK_NULL_HANDLE echo)
                    for j in range(wn):
                        out.append(
                            0 if (j >> 1) in null_mask
                            else cs_words[off + j])
                elif op == 'REXBUF':
                    cnt = exec_src(mpc - 1, 1, op, a, b, note)[0]
                    u64(cnt)
                    n = (cnt * max(b, 1) + 3) // 4
                    out.extend(exec_src(mpc - 1, n, op, a, b, note))
                elif op == 'REXEC':
                    out.extend(exec_src(mpc - 1, b, op, a, b, note))
                else:
                    raise FaultErr(FAULT['ROM'], 0, mpc)

        run_prog(self.rep_entry(rec['reply_prog']))
        return out


# ---------------------------------------------------------------------------
# random argument generation
# ---------------------------------------------------------------------------

class ArgGen:
    def __init__(self, model, rng):
        self.m = model
        self.rng = rng
        self.handles = {}

    def rand_scalar(self, base):
        n = self.m.scalar_bytes(base)
        if cat_bitmask(base) and base.name in G.MASKED_FLAGS:
            mask = self.m.profile.get('flag_masks', {}).get(base.name)
            if mask:
                enum_name = base.requires.name if base.requires else None
                vals = self.m.enum_ints(enum_name)
                if mask == 'ALL':
                    v = 0
                    for b in vals.values():
                        v |= b
                else:
                    try:
                        v = int(mask, 0)
                    except ValueError:
                        prefix = {'VkBufferUsageFlags': 'VK_BUFFER_USAGE_',
                                  'VkImageUsageFlags': 'VK_IMAGE_USAGE_',
                                  'VkDescriptorBindingFlags':
                                      'VK_DESCRIPTOR_BINDING_'}[base.name]
                        v = 0
                        for p in mask.split('|'):
                            v |= vals[prefix + p + '_BIT']
                return self.rng.randint(0, v) & v
        bits = n * 8
        return self.rng.getrandbits(min(bits, 32)) if n <= 4 else \
            self.rng.getrandbits(40) or 1

    def gen_member(self, parent, var, depth, partial=False):
        base = var.ty.base
        cat = base.category
        if var.name == 'sType':
            return None
        if var.is_p_next():
            return [] if self.rng.random() < 0.8 or depth > 1 else \
                self.gen_chain(parent)
        if var.is_dynamic_array() or var.is_blob():
            bound = self.m.array_bound(base, var.name) if cat in (
                vkxml.VkType.STRUCT, vkxml.VkType.UNION) else \
                min(8, self.m.blob_bound(var.name) // 4)
            n = self.rng.randint(0, min(int(bound), 4))
            return self.gen_elems(var, n, depth)
        if var.ty.is_static_array():
            dim_s = var.ty.static_array_size()
            try:
                dim = int(str(dim_s), 0)
            except ValueError:
                dim = self.m.const_int(dim_s)
            if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                return [self.gen_struct(base, depth + 1)
                        for _ in range(min(dim, 2))]
            if self.m.scalar_bytes(base) == 1:
                return 's%d' % self.rng.randint(0, 999)
            return [self.rand_scalar(base) for _ in range(dim)]
        if var.ty.is_pointer():
            if self.rng.random() < 0.2:
                return None
            if not self.m.gen.is_serializable(base):
                return None
            out = 'var_out' in var.attrs
            if cat == vkxml.VkType.HANDLE:
                return self.rng.getrandbits(40) | 1
            if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                return self.gen_struct(base, depth + 1, out)
            return self.rand_scalar(base)
        if cat == vkxml.VkType.HANDLE:
            return self.rng.getrandbits(40) | 1
        if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
            return self.gen_struct(base, depth + 1)
        if base.name == 'VkBool32':
            return self.rng.choice([0, 1]) \
                if self.m.profile.get('features', {}).get(
                    var.name, False) or not parent.name.endswith('Features') \
                else 0
        return self.rand_scalar(base)

    def _ty_has_handle(self, ty, depth=0):
        """True if struct/union `ty` has a HANDLE member (bounded recurse).
        pNext chain structs carrying HANDLE fields get random uncreated
        handles from gen_member — references no vkCreate* produced, so the
        frontend's operand resolve rightly misses them.  gen_chain skips
        such structs rather than emit an unresolvable reference."""
        if ty is None or depth > 4:
            return False
        for v in getattr(ty, 'variables', None) or []:
            bt = getattr(v, 'ty', None)
            bt = bt.base if bt is not None else None
            if bt is None:
                continue
            if getattr(bt, 'category', None) == vkxml.VkType.HANDLE:
                return True
            if getattr(bt, 'category', None) in (vkxml.VkType.STRUCT,
                                                  vkxml.VkType.UNION) and \
                    self._ty_has_handle(bt, depth + 1):
                return True
        return False

    def gen_chain(self, parent):
        out = []
        for nty in parent.p_next:
            if not self.m.chain_admit(nty):
                continue
            if self.rng.random() < 0.3 and not self._ty_has_handle(nty):
                out.append(self.gen_struct(nty, 2))
        return out[:2]

    def gen_elems(self, var, n, depth):
        """n elements of a dynamic array (or the blob/string payload)."""
        base = var.ty.base
        cat = base.category
        if cat == vkxml.VkType.DEFAULT and base.name == 'char' and \
                var.ty.indirection_depth() >= 2:
            return ['ext%d_%d' % (self.rng.randint(0, 999), i)
                    for i in range(n)]
        if var.is_blob():
            return self.rng.randbytes(n)
        if var.has_c_string():
            return 'str%d' % self.rng.randint(0, 999)
        if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
            return [self.gen_struct(base, depth + 1,
                                    'var_out' in var.attrs)
                    for _ in range(n)]
        return [self.rand_scalar(base) for _ in range(n)]

    # ---- len/condition coupling ---------------------------------------------
    # vk.xml `len` expressions tie an array's wire count to another member
    # (e.g. pCode <- codeSize/4, pSubmits <- submitCount,
    # pCommandBuffers <- pAllocateInfo->commandBufferCount).  Mesa encodes
    # `count` elements read from that member, so generated instances must
    # agree: pass 1 sets simple count members from the generated length,
    # pass 2 resizes every array to the evaluated count.

    def eval_len(self, expr, obj):
        import ast
        e = expr.strip().replace('->', '.')
        try:
            tree = ast.parse(e, mode='eval')
        except SyntaxError:
            return None

        def ev(node):
            if isinstance(node, ast.Expression):
                return ev(node.body)
            if isinstance(node, ast.Constant):
                return node.value if isinstance(node.value, int) else None
            if isinstance(node, ast.Name):
                # may be a count (int) or a parent struct (dict) for
                # 'parent->member' expressions
                return obj.get(node.id)
            if isinstance(node, ast.Attribute):
                base = ev(node.value)
                if isinstance(base, dict):
                    v = base.get(node.attr)
                    return v if isinstance(v, int) else None
                return None
            if isinstance(node, ast.BinOp):
                l, rr = ev(node.left), ev(node.right)
                if l is None or rr is None:
                    return None
                if isinstance(node.op, ast.Add):
                    return l + rr
                if isinstance(node.op, ast.Sub):
                    return l - rr
                if isinstance(node.op, ast.Mult):
                    return l * rr
                if isinstance(node.op, (ast.Div, ast.FloorDiv)):
                    return l // rr if rr else None
                return None
            if isinstance(node, ast.UnaryOp) and \
                    isinstance(node.op, ast.USub):
                v = ev(node.operand)
                return -v if v is not None else None
            return None

        return ev(tree)

    def _resolve_name(self, name, obj):
        """'(a->b)' -> (container_dict, key) or None."""
        parts = name.split('->')
        cur = obj
        for p in parts[:-1]:
            cur = cur.get(p)
            if not isinstance(cur, dict):
                return None
        if parts[-1] in cur:
            return cur, parts[-1]
        return None

    def invert_len(self, expr, obj, n):
        """Set the count member so that eval_len(expr) == n; returns True
        when the expr was invertible."""
        import re
        e = expr.strip()
        m = re.fullmatch(r'(\w+)', e)
        if m:
            if m.group(1) in obj:
                obj[m.group(1)] = n
                return True
            return False
        m = re.fullmatch(r'(\w+)->(\w+)\s*(?:/\s*(\d+))?', e)
        if m:
            a, b, k = m.group(1), m.group(2), m.group(3)
            sub = obj.get(a)
            if isinstance(sub, dict) and b in sub:
                sub[b] = n * (int(k) if k else 1)
                return True
            return False
        # general single-name solve (e.g. '(rasterizationSamples + 31)/32'):
        # the expr is monotonic in its one identifier, so probe upward for
        # the smallest value whose evaluation equals n
        idents = [x for x in re.findall(r'[A-Za-z_]\w*(?:->[A-Za-z_]\w*)*', e)
                  if x not in ('latexmath',)]
        if len(idents) == 1:
            res = self._resolve_name(idents[0], obj)
            if res:
                cont, key = res
                save = cont[key]
                for v in range(0, 8192):
                    cont[key] = v
                    got = self.eval_len(e, obj)
                    if got is not None and got >= n:
                        if got == n:
                            return True
                        break
                cont[key] = save
        return False

    def eval_cond(self, cond, obj):
        """IGNORABLE_LIST conditions, e.g.
        'val->sharingMode == VK_SHARING_MODE_CONCURRENT'."""
        import re
        e = cond.replace('val->', '').replace('val.', '')

        def rep(m):
            name = m.group(0)
            if name in self.m.api_consts:
                return str(self.m.api_consts[name])
            v = obj.get(name)
            return str(v) if isinstance(v, int) else name

        e2 = re.sub(r'\b[A-Za-z_]\w*\b', rep, e)
        e2 = e2.replace('&&', ' and ').replace('||', ' or ')
        e2 = re.sub(r'!(?!=)', ' not ', e2)
        try:
            return bool(eval(e2, {'__builtins__': {}}, {}))
        except Exception:
            return True

    def _invert_targets(self, expr, obj, n):
        """Like invert_len but returns [(container_dict, key, value)]
        without mutating; used to gather all arrays' requirements on a
        shared count member."""
        import re
        e = expr.strip()
        m = re.fullmatch(r'(\w+)', e)
        if m:
            if m.group(1) in obj:
                return [(obj, m.group(1), n)]
            return []
        m = re.fullmatch(r'(\w+)->(\w+)\s*(?:/\s*(\d+))?', e)
        if m:
            a, b, k = m.group(1), m.group(2), m.group(3)
            sub = obj.get(a)
            if isinstance(sub, dict) and b in sub:
                return [(sub, b, n * (int(k) if k else 1))]
            return []
        idents = [x for x in re.findall(r'[A-Za-z_]\w*(?:->[A-Za-z_]\w*)*',
                                        e) if x not in ('latexmath',)]
        if len(idents) == 1:
            res = self._resolve_name(idents[0], obj)
            if res:
                cont, key = res
                save = cont[key]
                for v in range(0, 8192):
                    cont[key] = v
                    got = self.eval_len(e, obj)
                    if got is not None and got >= n:
                        cont[key] = save
                        if got == n:
                            return [(cont, key, v)]
                        return []
                cont[key] = save
        return []

    def _null_parent(self, expr, obj):
        """True when a '<name>->member' length expression's parent
        argument is absent/None -- Mesa emits array_size(0) then
        (vn_encode_vkAllocateCommandBuffers reads
        'pAllocateInfo ? pAllocateInfo->commandBufferCount : 0')."""
        import re
        for name in re.findall(r'(\w+)\s*->', expr):
            v = obj.get(name)
            if v is None:
                return True
            if isinstance(v, dict) and self._null_parent(
                    expr[expr.index('->') + 2:], v):
                return True
        return False

    def fix_lens(self, ty, obj, _depth=0):
        """Reconcile count members and array lengths across the whole
        argument tree.  Several arrays may share one count member
        (e.g. vkAllocateDescriptorSets: pDescriptorSets via
        'pAllocateInfo->descriptorSetCount' and the nested pSetLayouts
        via 'descriptorSetCount'); gather every demand globally, assign
        each count the max, then resize -- iterate to a fixpoint."""
        changed = True
        it = 0
        while changed and it < 8:
            it += 1
            changed = False
            for t, d in self._iter_structs(ty, obj):
                changed |= self._fix_conditions(t, d)
            wants = {}
            for t, d in self._iter_structs(ty, obj):
                for var in t.variables:
                    if not (var.is_dynamic_array() or var.is_blob()):
                        continue
                    val = d.get(var.name)
                    n = len(val) if val is not None else 0
                    for expr in var.attrs.get('len_exprs', []):
                        if expr == 'null-terminated':
                            continue
                        for cont, key, want in self._invert_targets(
                                expr, d, n):
                            wants.setdefault((id(cont), key), []).append(
                                (cont, want))
            for (cid, key), vs in wants.items():
                cont = vs[0][0]
                m = max(w for _, w in vs)
                if cont.get(key) != m:
                    cont[key] = m
                    changed = True
            for t, d in self._iter_structs(ty, obj):
                changed |= self._resize_arrays(t, d)
        return changed

    def _iter_structs(self, ty, obj, depth=0):
        """Yield (type, dict) for obj and every nested struct instance:
        pointer targets, array elements, value members, pNext nodes."""
        if depth > 6 or not isinstance(obj, dict):
            return
        yield ty, obj
        for var in ty.variables:
            v = obj.get(var.name)
            if isinstance(v, dict) and \
                    isinstance(v.get('_ty'), vkxml.VkType):
                yield from self._iter_structs(v['_ty'], v, depth + 1)
            elif isinstance(v, (list, tuple)):
                for e in v:
                    if isinstance(e, dict) and \
                            isinstance(e.get('_ty'), vkxml.VkType):
                        yield from self._iter_structs(e['_ty'], e,
                                                      depth + 1)

    def _fix_conditions(self, ty, obj):
        """IGNORABLE_LIST conditions: array not on the wire when false."""
        changed = False
        for var in ty.variables:
            if not (var.is_dynamic_array() or var.is_blob()):
                continue
            cond = var.attrs.get('condition')
            if cond is not None and not self.eval_cond(cond, obj):
                if len(obj.get(var.name) or []) != 0:
                    obj[var.name] = [] if not var.is_blob() else b''
                    changed = True
        return changed

    def _resize_arrays(self, ty, obj):
        """pass 2 for one level: resize arrays to the evaluated count;
        a length expression whose parent pointer is None counts as 0
        on the wire (Mesa reads 'ptr ? ptr->count : 0')."""
        changed = False
        arrs = [v for v in ty.variables
                if v.is_dynamic_array() or v.is_blob()]
        # pass 2: resize arrays to the evaluated count; a length
        # expression whose parent pointer is None counts as 0 on the
        # wire (Mesa reads 'ptr ? ptr->count : 0')
        for var in arrs:
            for expr in var.attrs.get('len_exprs', []):
                if expr == 'null-terminated':
                    continue
                n = self.eval_len(expr, obj)
                if n is None:
                    if self._null_parent(expr, obj):
                        n = 0
                    else:
                        continue
                base = var.ty.base
                cat = base.category
                bound = self.m.array_bound(base, var.name) if cat in (
                    vkxml.VkType.STRUCT, vkxml.VkType.UNION) else \
                    self.m.blob_bound(var.name)
                n = max(0, min(int(bound), n))
                cur = obj.get(var.name)
                curlen = len(cur) if cur is not None else 0
                if curlen == n:
                    continue
                changed = True
                if isinstance(cur, str):
                    obj[var.name] = (cur + 'x' * n)[:n]
                elif isinstance(cur, (bytes, bytearray)):
                    cur = bytes(cur)
                    obj[var.name] = cur[:n] if curlen > n else \
                        cur + self.rng.randbytes(n - curlen)
                else:
                    cur = list(cur or [])
                    if curlen > n:
                        obj[var.name] = cur[:n]
                    else:
                        obj[var.name] = cur + self.gen_elems(
                            var, n - curlen, 0)
                break   # first numeric len expr wins
        return changed

    def gen_struct(self, ty, depth=0, partial=False):
        if ty.category == vkxml.VkType.UNION:
            tag = vn_protocol.Gen.UNION_DEFAULT_TAGS[ty.name]
            var = ty.variables[tag]
            return {var.name: self.gen_member(ty, var, depth)}
        obj = {'_ty': ty}
        if ty.s_type:
            obj['sType'] = ty.s_type
        for var in ty.variables:
            if var.name == 'sType':
                continue
            obj[var.name] = self.gen_member(ty, var, depth)
        self.fix_lens(ty, obj)
        return obj

    def gen_command(self, cmd_name):
        ty = next(t for t in
                  self.m.gen.supported_types[vkxml.VkType.COMMAND]
                  if t.name == cmd_name)
        args = {}
        for var in ty.variables:
            args[var.name] = self.gen_member(ty, var, 0)
        self.fix_lens(ty, args)
        return args


def cat_bitmask(base):
    return base.category == vkxml.VkType.BITMASK


# ---------------------------------------------------------------------------
# record formatting
# ---------------------------------------------------------------------------

def rec_words(rec):
    """apu_vn_op_t as 76 u32 words (see g6lc_apu_vn_tables.md)."""
    w = [(rec['type'] or 0) & 0xFFFFFFFF,
         (rec['flags'] or 0) & 0xFFFFFFFF]
    for q in rec['q']:
        w += [q & 0xFFFFFFFF, (q >> 32) & 0xFFFFFFFF]
    w += [k & 0x3F for k in rec['kind']]
    w += [rl & 7 for rl in rec['role']]
    w += [rec['qv'] & 0xFF]
    w += [i & 0xFFFFFFFF for i in rec['imm']]
    w += [rec['immv'] & 0xFFFF]
    w += [c & 0xFFFFFFFF for c in rec['cnt']]
    w += [rec['blob'][0][0] & 0xFFFF, rec['blob'][0][1] & 0x1FFFF,
          rec['blob'][1][0] & 0xFFFF, rec['blob'][1][1] & 0x1FFFF]
    pres = 0
    for i, p in enumerate(rec['pres']):
        if p:
            pres |= 1 << i
    w += [pres]
    chain = [i & 0xFFFF for _, i in rec['chain']][:8]
    chain += [0] * (8 - len(chain))
    w += chain
    w += [len(rec['chain']) & 0xF, rec['obj_kind'] & 0x3F,
          rec['reply_prog'] & 0xFF, rec['words'] & 0xFFFF,
          rec['fault'] & 0xF, rec['fault_word'] & 0xFFFF,
          rec['fault_val'] & 0xFFFFFFFF]
    w += [len(rec['pay']) & 0xFFFF]
    assert len(rec['pay']) <= EXP_PAY, \
        'payload %d exceeds .exp region %d' % (len(rec['pay']), EXP_PAY)
    w += [x & 0xFFFFFFFF for x in rec['pay']]
    w += [0] * (EXP_WORDS + EXP_PAY - len(w))
    assert len(w) == EXP_WORDS + EXP_PAY, len(w)
    return w


def fmt_rec(rec):
    chain = ','.join('%d.%d' % (s, t) for s, t in rec['chain']) or '-'
    return ('%d %d %d %d w=%d fw=%d fv=%X | %s | %s | %s | %s | %s | %s | %d'
            % (rec['type'], rec['flags'], rec['reply_prog'], rec['fault'],
               rec['words'], rec['fault_word'], rec['fault_val'],
               ' '.join('%X' % q for q in rec['q']),
               ' '.join('%X' % i for i in rec['imm']),
               ' '.join('%X' % c for c in rec['cnt']),
               ' '.join('%X.%X' % b for b in rec['blob']),
               ' '.join('%X' % p for p in rec['pres']),
               chain, rec['obj_kind']))


def to_jsonable(v):
    if isinstance(v, dict):
        out = {k: to_jsonable(x) for k, x in v.items() if k != '_ty'}
        if '_ty' in v:
            out['_ty'] = v['_ty'].name
        return out
    if isinstance(v, (bytes, bytearray)):
        return {'$bytes': bytes(v).hex()}
    if isinstance(v, (list, tuple)):
        return [to_jsonable(x) for x in v]
    return v


def mutate_words(model, asm, sim, cmd_name, words, rng):
    """One mutated stream.  Uses the decode trace to target a specific
    fault class; returns (words, mutation-name) or (None, None)."""
    kind = rng.choice(['type', 'stype', 'pnext', 'flags', 'trunc',
                       'handle', 'bound'])
    w = list(words)
    sim.run(words, want_trace=True)
    tr = sim.trace or []
    dec = asm['dec_ops']

    if kind == 'type':
        w[0] = 0xFFFF
        return w, 'type'
    if kind == 'trunc':
        if len(w) <= 4:
            return None, None
        return w[:rng.randint(2, len(w) - 1)], 'trunc'
    if kind == 'stype':
        for mpc, op, pos in tr:
            if op == 'STYPE':
                w[pos] = (w[pos] ^ 0x00FFFFFF) | 0x80000000
                return w, 'stype'
        return None, None
    if kind == 'flags':
        for mpc, op, pos in tr:
            if op == 'FLAGS':
                mask = model.consts[dec[mpc][2]]
                w[pos] = (w[pos] | (~mask)) & 0xFFFFFFFF
                if w[pos] & ~mask & 0xFFFFFFFF:
                    return w, 'flags'
        return None, None
    if kind == 'handle':
        for mpc, op, pos in tr:
            if op == 'HANDLE':
                role = dec[mpc][1] & 7
                if role == G.ROLES['LOOKUP']:
                    w[pos] = 0
                    w[pos + 1] = 0
                    return w, 'handle'
        return None, None
    if kind == 'bound':
        for mpc, op, pos in tr:
            if op == 'ARRAY':
                bound = model.arr_meta[dec[mpc][2]]
                w[pos] = (bound + 1) & 0xFFFFFFFF
                w[pos + 1] = 0
                return w, 'bound'
            if op == 'BLOB':
                meta = model.blob_meta[dec[mpc][2]]
                eb = meta & 0xFF
                maxw = (meta >> 8) & 0xFFFFFF
                cnt = ((maxw + 1) * 4 + eb - 1) // eb
                w[pos] = cnt & 0xFFFFFFFF
                w[pos + 1] = 0
                return w, 'bound'
        return None, None
    if kind == 'pnext':
        for mpc, op, pos in tr:
            if op == 'PNEXT' and pos + 2 < len(w):
                # terminator presence word -> make it look like a chain
                # entry with an unknown sType
                if w[pos] == 0 and w[pos + 1] == 0:
                    w[pos] = 1
                    w[pos + 1] = 0
                # existing chain / injected header: corrupt sType
                w[pos + 2] = 0xFEEDFACE
                return w, 'pnext'
        return None, None
    return None, None


def build_assembly(model):
    asm = model.assemble()
    # decode entry: type -> mpc
    dec_entry = {}
    type_to_cmd = {i['type_id']: n for n, i in model.cmd_info.items()}
    for t, n in type_to_cmd.items():
        dec_entry[t] = asm['entry_of_cmd'][n]
    asm['dec_entry'] = dec_entry
    asm['dec_ops'] = asm['dec']
    # reply entry: reply prog id -> reply ROM mpc
    asm['rep_entry'] = {rid: asm['mpc_of_rep'][('reply', n)]
                        for n, rid in model.reply_ids.items()}
    return model, asm


def member_skeleton(model, var, off, consts):
    """Mark required-constant positions (u64 array_size markers, union
    default tags) inside a reply struct body's word layout; mirrors
    member_words() in the generator."""
    base = var.ty.base
    cat = base.category
    if var.ty.is_static_array():
        dim_s = var.ty.static_array_size()
        try:
            dim = int(str(dim_s), 0)
        except ValueError:
            dim = model.const_int(dim_s)
        consts[off] = dim & 0xFFFFFFFF
        consts[off + 1] = (dim >> 32) & 0xFFFFFFFF
        off += 2
        if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
            for _ in range(dim):
                off = struct_skeleton(model, base, off, consts)
        else:
            sz = model.scalar_bytes(base)
            off += (dim * sz + 3) // 4
        return off
    if cat == vkxml.VkType.UNION:
        tag = vn_protocol.Gen.UNION_DEFAULT_TAGS.get(base.name)
        if tag is None:
            return off + (model.struct_words(base) or 0)
        consts[off] = tag
        return member_skeleton(model, base.variables[tag], off + 1,
                               consts)
    if cat == vkxml.VkType.STRUCT:
        return struct_skeleton(model, base, off, consts)
    sz = model.scalar_bytes(base)
    return off + ((sz + 3) // 4 if sz else 1)


def struct_skeleton(model, ty, off, consts):
    for var in ty.variables:
        if var.name in ('sType', 'pNext'):
            continue
        off = member_skeleton(model, var, off, consts)
    return off


def gen_reply_exec(model, asm, rep_sim, cmd, ty, cs_words, rec, result,
                   rng):
    """-> (exec_words, reply_words) for one decoded instance.

    EXEC values are generated coherently: a count output equals the
    count of the array op that follows it on the wire (Mesa's
    vn_decode_array_size sets fatal when the wire size != expected).
    Array wire counts themselves come from the request's recorded
    element/byte count (the count u64 immediately before the blob
    payload in the CS)."""
    info = model.cmd_info[cmd]
    prog = model.reply_progs[('reply', cmd)]
    base_mpc = rep_sim.rep_entry(info['reply_id'])
    rexbuf = {}              # rep mpc -> (count, elem base, elem bytes, consts)
    rexec = {}               # rep mpc -> {word off: const value}
    val_of = {}              # rep mpc -> u64 value for EXEC src
    arr = []                 # (prog idx, wire element count)
    for i, (op, a, b, note) in enumerate(prog):
        if op == 'RBLOB':
            off = rec['blob'][a][0]
            cnt = cs_words[off - 2] | (cs_words[off - 1] << 32)
            arr.append((i, cnt))
        elif op == 'REXBUF':
            var = next(v for v in ty.variables if v.name == note)
            elem = var.ty.base
            slot = info['blob_map'].get(note)
            cnt = 0
            if slot is not None:
                off = rec['blob'][slot][0]
                cnt = cs_words[off - 2] | (cs_words[off - 1] << 32)
            eb = max(b, 1)
            cnt = min(cnt, max(1, 256 // eb))
            arr.append((i, cnt))
            ec = {}
            if eb % 4 == 0 and elem is not None \
                    and elem.category in (vkxml.VkType.STRUCT,
                                          vkxml.VkType.UNION):
                struct_skeleton(model, elem, 0, ec)
            rexbuf[base_mpc + i] = (cnt, elem, eb, ec)
        elif op == 'REXEC':
            ec = {}
            ety = model.reg.type_table.get(note)
            if ety is not None:
                struct_skeleton(model, ety, 0, ec)
            rexec[base_mpc + i] = ec
    for i, (op, a, b, note) in enumerate(prog):
        if op in ('RU32', 'RU64') and a == G.SRC['EXEC'] \
                and note.endswith('Count'):
            val_of[base_mpc + i] = \
                next((c for j, c in arr if j > i), 0)
    exec_w = []

    def rexbuf_payload(cnt, elem, eb, ec):
        if eb % 4 == 0:
            if elem is not None and getattr(elem, 's_type', None):
                # chainable element: sType + NULL pNext u64 + body
                st = model.stype_values[elem.s_type]
                body = eb // 4 - 3
                w = []
                for _ in range(cnt):
                    ew = [st, 0, 0] + \
                        [rng.getrandbits(32) for _ in range(body)]
                    for pos, v in ec.items():
                        ew[3 + pos] = v & 0xFFFFFFFF
                    w += ew
                return w
            w = [rng.getrandbits(32) for _ in range(cnt * eb // 4)]
            ew = eb // 4
            for i in range(cnt):
                for pos, v in ec.items():
                    w[i * ew + pos] = v & 0xFFFFFFFF
            return w
        raw = rng.randbytes(cnt * eb)
        return [int.from_bytes(raw[i * 4:(i + 1) * 4].ljust(4, b'\0'),
                               'little')
                for i in range((cnt * eb + 3) // 4)]

    def supply(mpc, n, op, a, b, note):
        if op == 'REXBUF':
            cnt, elem, eb, ec = rexbuf[mpc]
            w = [cnt & 0xFFFFFFFF] if n == 1 else \
                rexbuf_payload(cnt, elem, eb, ec)
        elif mpc in val_of:
            w = [val_of[mpc] & 0xFFFFFFFF]
            if n > 1:
                w.append((val_of[mpc] >> 32) & 0xFFFFFFFF)
            w += [rng.getrandbits(32) for _ in range(n - len(w))]
        else:
            w = [rng.getrandbits(32) for _ in range(n)]
        if op == 'REXEC':
            ec = rexec.get(mpc)
            if ec is None:
                ety = model.reg.type_table.get(note)
                ec = {}
                if ety is not None:
                    struct_skeleton(model, ety, 0, ec)
                rexec[mpc] = ec
            for pos, v in ec.items():
                if pos < len(w):
                    w[pos] = v & 0xFFFFFFFF
        exec_w.extend(w)
        return w

    rep = rep_sim.run(cs_words, rec, result, supply)
    return exec_w, rep


# ---------------------------------------------------------------------------
# session vectors: a Python mirror of g6lc_apu_vnfront (§4c/§6)
# ---------------------------------------------------------------------------
#
# The session stream exercises one instance -> physical-device queries ->
# device -> queue -> memory/buffer -> shader -> layouts/pipeline ->
# descriptors -> command pool -> allocate -> begin -> bind/dispatch -> end
# -> submit -> waits -> reverse destroys ordering, then the five negative
# arms of the design doc, each after a full reset.  FrontModel replicates
# the sequencer's ObjTab/CmdRec/cmdexec-visible semantics so the .exp can
# carry per-command expected {result, reply, live count, record, work}.
#
# .exp record (386 words + FFFFFFFF FFFFFFFF sentinel):
#   0   cs_base            1   cs_len (words)
#   2   cmd_type           3   flags: bit0 has_reply, bit1 has_record,
#                          bit2 has_work, bit3 reset_before,
#                          bit4 gate work port, bit5 reply has wild
#                          words (S-TS: FFFFFFFF pairs are don't-care)
#   4   expected result    5   expected rep_words
#   6   expected ObjTab live count after the command
#   7   expected fault
#   8..23   expected appended record (16 words, rec[32*i +: 32])
#   24  n_work             25..32 work ctypes (max 8)
#   33  n_rep              34..385 reply words (max 352)

VK_OK = 0
VK_NOT_READY = 1
VK_ERR_OOM = 0xFFFFFFFE
VK_ERR_OOPM = 0xFFFFFFFB   # VK_ERROR_OUT_OF_POOL_MEMORY (F5)
VK_ERR_FRAG = 0xFFFFFFF4   # VK_ERROR_FRAGMENTED_POOL (G3b-iii)
VK_ERR_LOST = 0xFFFFFFFC
VK_ERR_FEATURE = 0xFFFFFFF8
VK_ERR_UNKNOWN = 0xFFFFFFF3
VK_ERR_VALIDATION_FAILED = 0xC4650B08   # VK_ERROR_VALIDATION_FAILED
VK_ERR_FEATURE_NOT_PRESENT = 0xFFFFFFF8     # -8
# graphics-pipeline ObjPay state block (vnfront gp_pay_w w0..w70)
GP_PAY_WORDS = 71
# vertex-attribute formats vnfront f_vattr_ok / rast gather accept
VATTR_OK = frozenset((9, 10, 13, 14, 16, 17, 20, 21, 23, 24, 27, 28,
                      37, 38, 41, 42, 70, 71, 74, 75, 76, 77, 78, 81,
                      82, 83, 84, 85, 88, 89, 90, 91, 92, 95, 96, 97,
                      98) + tuple(range(99, 110)))
VK_ERR_EXT_HANDLE = 0xC4641CBD   # VK_ERROR_INVALID_EXTERNAL_HANDLE
VK_ERR_FMTNS = 0xFFFFFFF5        # VK_ERROR_FORMAT_NOT_SUPPORTED
# §22.3 S-TS: timestamp query slots commit this marker — the RTL stamps
# the real free-running ts_cnt_q engine-cycle count, which the stream
# model cannot predict.  _query_results emits it as the u64 value, so
# .exp reply words arrive as FFFFFFFF pairs under the rep_wild flag.
QRY_TS_WILD = 0xFFFFFFFFFFFFFFFF
VK_EVENT_SET, VK_EVENT_RESET = 3, 4      # G3b-iii event replies

CB_REC, CB_EXEC, CB_PEND, CB_INV = 1, 2, 4, 8

# §5a G3b-iii: command buffers live in PayMem — a 64-word descriptor
# block per buffer (g6lc_apu_cmdrec_pkg.sv indices) plus chained
# 1024-word record/payload chunks.
CBD_WORDS = 64
CB_CHUNK = 1024              # record/payload chunk words
CB_REC_ROWS = 63             # record rows per chunk (w16..w1023)
CBF_REC, CBF_SEALED, CBF_SECONDARY = 0, 1, 2
CBF_OTIME, CBF_SIMULT, CBF_RPCONT = 3, 4, 5   # w0 flag bits
CBD_W0 = 0                    # flags
CBD_COUNT = 1                 # record count
CBD_RECH, CBD_RECT, CBD_ROW = 2, 3, 4
CBD_PAYH, CBD_PAYT, CBD_PTOP = 5, 6, 7
CBD_POOL = 8                  # pool {gen,slot}
CBD_OWN = 9                   # own {gen,slot}
CBD_PPREV, CBD_PNEXT = 10, 11
DS_FREE_MAX = 64              # vnfront_pkg DsFreeMax extents/pool

KIND = {}      # filled from the model
SESSION_EXP_N = 386
SESSION_MAX_REP = 352

# §7b geometry (defaults; --paywords overrides the ObjPay size)
# ObjPay arena words = the RTL default PayMemBytes (16 MiB) / 4 —
# vgtop/vgsys/sys elaborate 16 MiB; a smaller mirror predicted FULL for
# recmany/allocmany where the device succeeds (payfull passes its own)
PAY_WORDS = 16 * 1024 * 1024 // 4
PAY_STAGE = 32768
# §multi-draw-indirect: one indirect-draw record issues one work item per
# stride-stepped Vk*IndirectCommand.  The RTL loops unbounded (bounded only
# by the operand extent); the golden bounds the predicted work list so a
# degenerate stride==0/astronomic drawCount cannot grow it without limit —
# any real vector stays far below this profile ceiling.
IND_WORK_MAX = 1 << 16
APU_VN_FAULT_PAYLOAD = 9
# §7b/5a-ii: pipelines keep no ObjPay extent — the staged payload is
# consumed at creation and the object carries {slot, layout} in aux.
# G1c: render passes / framebuffers DO park the verbatim keep words
# (attachments, subpass refs; rp id, view ids, w/h/l) — same auxhi
# {base[63:48], words[47:32]} convention as the layouts.
PAY_KINDS = ('VkDescriptorSetLayout', 'VkPipelineLayout',
             'VkRenderPass', 'VkFramebuffer')
# §7b/5a-ii: kinds whose retire needs a pre-LOOKUP for the aux extent
# (ShaderCore slot for modules/pipelines, vgpages for device memory;
# §12.3 F5: descriptor pools hold a vgpages extent in aux[31:0])
AUXRET_KINDS = ('VkShaderModule', 'VkPipeline', 'VkDeviceMemory',
                'VkDescriptorPool')
SH_SLOTS = 8
# aperture allocator geometry == APU_VG_PAGES / APU_VG_PAGE_BYTES
# (g6lc_apu_vg_pkg.sv): 24576 x 4 KiB pages over the 96 MiB managed
# window — the guest kernel packs MAP_BLOB offsets at 4 KiB density.
# 2026-11-09: private arena 8 -> 32 MiB (managed 72 -> 96 MiB) for
# CTS memory.binding device-local allocations; objmem moves up.
VGP_PAGES = 24576
VGP_PAGE = 4096
RAST_SCRATCH_BYTES = 128 * 1024  # APU_RAST_SCRATCH_BYTES, excluding optional vertex cache
# §12.3 F5: APU_VG_GUEST_BYTES — guest-mappable span (SHM_LEN); the
# pages above it are the device-private arena (ALLOC_PRIV) the kernel's
# shm drm_mm can never select.  64 MiB (§5a revision 2026-10-16 —
# five Venus devices pin ~57 MiB of MAPPABLE blobs)
VGP_GUEST_BYTES = 0x04000000
VGP_GUEST_PAGES = VGP_GUEST_BYTES // VGP_PAGE

# §12.3 C: APU_MEM_UNBACKED — a type-1 (host-visible) VkDeviceMemory's
# aux[63:32] until MAP_BLOB establishes backing in the guest window;
# any engine use of an unbacked extent fails truthfully
UNBACKED = 0xFFFFFFFF


def fnv1a(h, w):
    """§12.3 F5-d: FNV-1a 32-bit step matching vnfront's fnv1a_w."""
    return ((h ^ (w & 0xFFFFFFFF)) * 0x01000193) & 0xFFFFFFFF


# ---- §12.3 C/5b: device image layout (mirrors vnfront/xfer f_mdim /
# f_mpitch: off(layer,mip) = layer*layer_bytes + mip_off[mip]) ---------
_IMG_VK2D = _IMG_BPP = None


def img_fmt_tables(model):
    """-> (vk2dfmt[256], bpp[16], attr[16]) generated once."""
    global _IMG_VK2D, _IMG_BPP
    if _IMG_VK2D is None:
        _names, _IMG_VK2D, _IMG_BPP, _attr = model.img_fmt_tables()
    return _IMG_VK2D, _IMG_BPP


def img_fmt_id(model, vkfmt):
    """wire VkFormat -> device id, or 0xFF unsupported."""
    v2d, _b = img_fmt_tables(model)
    return v2d[vkfmt] if 0 <= vkfmt < 256 else 0xFF


def img_mdim(d, m):
    s = d >> m
    return s if s else 1


def img_mpitch(model, w, did, m):
    _v, bpp = img_fmt_tables(model)
    return (img_mdim(w, m) * bpp[did] + 63) & ~63


def img_layer_bytes(model, w, h, did, mips):
    return sum(img_mpitch(model, w, did, m) * img_mdim(h, m)
               for m in range(mips))


def img_mipcap(ext):
    """floor(log2(ext))+1, matching vnfront f_mipcap."""
    n = 1
    e = ext if ext else 1
    i = 1
    while i < 13 and (e >> i):
        n = i + 1
        i += 1
    return n


def img_view_dim(vt):
    return {0: 2, 1: 0, 2: 4, 3: 5, 4: 3, 5: 1}.get(vt, 7)


def img_view_compat(ity, dim, base, count, ilays):
    if ity == 0:
        return dim in (2, 3)
    if ity == 1:
        if dim in (0, 1):
            return True
        if dim == 5:
            return count == 6 and base + 6 <= ilays
        return False
    if ity == 2:
        return dim == 4 and base == 0 and count == 1
    return False


def f32_q44(f):
    """fp32 bits -> unsigned q4.4 (clamp [0, 15.9375], round-nearest),
    mirroring vnfront f_f32_q44."""
    if f & 0x80000000:
        return 0
    e = (f >> 23) & 0xFF
    if e >= 131:
        return 0xFF
    p = (1 << 23) | (f & 0x7FFFFF)
    sh = 146 - e
    if sh <= 0:
        return 0xFF
    return min(0xFF, (p + (1 << (sh - 1))) >> sh)

# §12.3 C/5b-r2: CLEAR colour conversions — bit-exact mirrors of the
# g6lc_apu_xfer XClrPat/XSrEnc path (fp32 source words; uint/flt
# formats take the VkClearColorValue union words raw)
def cl_f32_u8(f):
    """fp32 bits -> UNORM8, clamped round-to-nearest (f_f32_u8)."""
    if f & 0x80000000:
        return 0
    e = (f >> 23) & 0xFF
    if e >= 127:
        return 0xFF
    p = ((1 << 23) | (f & 0x7FFFFF)) * 255
    sh = 150 - e
    term = (1 << (sh - 1)) if sh - 1 < 40 else 0
    return (p + term) >> sh


def cl_f32_u24(f):
    """fp32 bits -> UNORM24 (f_f32_u24); the D24S8 depth lane [23:0].
    Mirrors rast f_f32_u24: mantissa*16777215, exp-biased shift 150-e,
    sign/zero->0, e>=127->max.  Depth domain is [0,1] so no 48-bit wrap."""
    if f & 0x80000000:
        return 0
    e = (f >> 23) & 0xFF
    if e == 0:
        return 0
    if e >= 127:
        return 0xFFFFFF
    p = ((1 << 23) | (f & 0x7FFFFF)) * 16777215
    sh = 150 - e
    term = (1 << (sh - 1)) if 0 < sh - 1 < 48 else 0
    return ((p + term) >> sh) & 0xFFFFFF


def cl_f32_l16(f):
    """fp32 bits -> linear 16 (f_f32_l16); feeds the sRGB search."""
    if f & 0x80000000:
        return 0
    e = (f >> 23) & 0xFF
    if e >= 127:
        return 0xFFFF
    p = ((1 << 23) | (f & 0x7FFFFF)) * 65535
    sh = 150 - e
    term = (1 << (sh - 1)) if sh - 1 < 48 else 0
    return ((p + term) >> sh) & 0xFFFF


def cl_f32_u16(f):
    """fp32 bits -> UNORM16, clamped round-to-nearest (f_f32_u16);
    the D16_UNORM depth-clear lane."""
    if f & 0x80000000:
        return 0
    e = (f >> 23) & 0xFF
    if e == 0:
        return 0
    if e >= 127:
        return 0xFFFF
    p = ((1 << 23) | (f & 0x7FFFFF)) * 65535
    sh = 150 - e
    return ((p + (1 << (sh - 1))) >> sh) & 0xFFFF


def cl_f32_u12(f):
    """fp32 bits -> UNORM12, clamped round-to-nearest (f_f32_u12);
    feeds the sRGB search (lin12_to_srgb8) on sRGB attachments."""
    if f & 0x80000000:
        return 0
    e = (f >> 23) & 0xFF
    if e == 0:
        return 0
    if e >= 127:
        return 0xFFF
    p = ((1 << 23) | (f & 0x7FFFFF)) * 4095
    sh = 150 - e
    return ((p + (1 << (sh - 1))) >> sh) & 0xFFF


def f16pack(v):
    """python float -> fp16 bits ('e' half, round-to-nearest)."""
    return struct.unpack('<H', struct.pack('<e', v))[0]


def f16u8(h):
    """fp16 bits -> UNORM8: exact fp16->fp32 widen then f_f32_u8."""
    fv = struct.unpack('<e', struct.pack('<H', h & 0xFFFF))[0]
    fb = struct.unpack('<I', struct.pack('<f', fv))[0]
    return cl_f32_u8(fb)


def cl_f32_f16(f):
    """fp32 bits -> fp16 bits, RNE, saturate to inf (f_f32_f16)."""
    s = (f >> 31) & 1
    e = (f >> 23) & 0xFF
    if e == 0xFF:
        return (s << 15) | (0x1F << 10) | (1 if f & 0x7FFFFF else 0)
    if e >= 143:
        return (s << 15) | (0x1F << 10)
    if e < 102:
        return s << 15
    m = (1 << 23) | (f & 0x7FFFFF)
    if e >= 113:
        mr = (f >> 13) & 0x3FF
        if (f >> 12) & 1 and ((f & 0xFFF) or ((f >> 13) & 1)):
            mr += 1
        return ((s << 15) + ((e - 112) << 10) + mr) & 0xFFFF
    sh = 126 - e
    half = 1 << (sh - 1)
    msh = m >> sh
    if (m & half) and ((m & (half - 1)) or (msh & 1)):
        msh += 1
    return (s << 15) | (msh & 0x7FF)


def img_clear_texel(model, did, cw):
    """packed CLEAR texel (bpp bytes, component j at byte j) — the
    XClrPat selection on APU_VN_IMG_ATTR: uint/flt raw, half ->
    f32->f16, sRGB -> LUT encode (colour comps only), else UNORM8;
    BGRA swaps components 0/2."""
    _n, _v2d, bpp, attr = model.img_fmt_tables()
    # device fmt 14 = D24S8 depth-stencil: the packed word is
    # {stencil[31:24], depth_unorm24[23:0]} — the stencil byte rides the
    # clear colour uint32[1] slot's low byte and the depth is the float32
    # in uint32[0] converted to unorm24 (f_f32_u24), not a per-component
    # UNORM8 encode.
    if did == 14:
        return (((cw[1] if len(cw) > 1 else 0) & 0xFF) << 24 |
                cl_f32_u24(cw[0])).to_bytes(4, 'little')
    at = attr[did]
    nc = (at & 7) + 1
    cb = bpp[did] * 8 // nc
    tex = 0
    for c in range(nc):
        alpha = nc == 4 and c == 3
        if at & 0x18:
            cv = cw[c] & ((1 << cb) - 1)
        elif at & 0x20:
            cv = cl_f32_f16(cw[c])
        elif at & 0x80 and not alpha:
            cv = srgb_lut.lin16_to_srgb8(cl_f32_l16(cw[c]))
        else:
            cv = cl_f32_u8(cw[c])
        cj = 2 - c if (at & 0x40 and c < 3) else c
        tex |= cv << (cj * cb)
    return tex.to_bytes(bpp[did], 'little')


def img_mip_off(model, w, h, did, m):
    return sum(img_mpitch(model, w, did, i) * img_mdim(h, i)
               for i in range(m))


def img_dev_foot(model, words, im):
    """device-layout footprint after the same-address upload: only the
    (layer, mip) row data lands — pitch padding keeps the blob init
    (zero), so the expected footprint is not the staging pattern."""
    _v, bpp = img_fmt_tables(model)
    bpp_ = bpp[im['fmt']]
    layb = img_layer_bytes(model, im['w'], im['h'], im['fmt'],
                           im['mips'])
    src = bytearray(b''.join(struct.pack('<I', w) for w in words))
    ba = bytearray(len(src))
    for l in range(im['layers']):
        off = 0
        for m in range(im['mips']):
            wm, hm = img_mdim(im['w'], m), img_mdim(im['h'], m)
            pt = img_mpitch(model, im['w'], im['fmt'], m)
            rb = wm * bpp_
            for y in range(hm):
                s = l * layb + off + y * pt
                ba[s:s + rb] = src[s:s + rb]
            off += pt * hm
    return [struct.unpack('<I', bytes(ba[4 * i:4 * i + 4]))[0]
            for i in range(len(words))]


def img_clear_words(model, words, im, cw, ranges):
    """apply vkCmdClearColorImage to a device-layout word image.
    im = {w,h,fmt,mips,layers[,smp]}; cw = four colour words;
    ranges = [(aspect, baseMip, levelCount, baseLayer, layerCount)] —
    every (layer, mip) in every aspect==COLOR range gets the packed
    texel per texel; untouched subresources keep their words.
    MSAA: im['smp']=log2(samples); the clear writes the SAME texel to
    every sample plane — sample-planar addressing is
    layer*(layb<<smp) + sample*layb + mip_off + row*pitch + x*bpp."""
    _v, bpp = img_fmt_tables(model)
    bpp_ = bpp[im['fmt']]
    tb = img_clear_texel(model, im['fmt'], cw)
    smp = im.get('smp', 0)
    ns = 1 << smp
    layb = img_layer_bytes(model, im['w'], im['h'], im['fmt'],
                           im['mips'])
    lstride = layb << smp
    ba = bytearray(b''.join(struct.pack('<I', w) for w in words))
    for asp, bm, lc, bl, nl in ranges:
        if asp != 1:
            continue
        for l in range(bl, bl + nl):
            for m in range(bm, bm + lc):
                wm, hm = img_mdim(im['w'], m), img_mdim(im['h'], m)
                pt = img_mpitch(model, im['w'], im['fmt'], m)
                moff = img_mip_off(model, im['w'], im['h'],
                                   im['fmt'], m)
                for sm in range(ns):
                    off = l * lstride + sm * layb + moff
                    for y in range(hm):
                        for x in range(wm):
                            s = off + y * pt + x * bpp_
                            ba[s:s + bpp_] = tb
    return [struct.unpack('<I', bytes(ba[4 * i:4 * i + 4]))[0]
            for i in range(len(words))]


def img_dclear_texel(model, did, depth):
    """packed depth-clear texel — the XClrPat is_dclr arm: D32_SFLOAT
    (dev fmt 12) stores the fp32 bits raw, D16_UNORM (13) the
    cl_f32_u16 conversion."""
    _n, _v2d, bpp, attr = model.img_fmt_tables()
    if did == 13:
        return cl_f32_u16(depth).to_bytes(2, 'little')
    return depth.to_bytes(4, 'little')


def img_dclear_words(model, words, im, depth, ranges):
    """apply vkCmdClearDepthStencilImage to a device-layout word
    image — img_clear_words' depth twin: aspect==DEPTH ranges only,
    every (layer, mip) texel of every range gets img_dclear_texel;
    pitch padding is not written.  MSAA: im['smp']=log2(samples); the
    clear writes the SAME depth texel to every sample plane
    (sample-planar addressing, see img_clear_words)."""
    _v, bpp = img_fmt_tables(model)
    bpp_ = bpp[im['fmt']]
    tb = img_dclear_texel(model, im['fmt'], depth)
    smp = im.get('smp', 0)
    ns = 1 << smp
    layb = img_layer_bytes(model, im['w'], im['h'], im['fmt'],
                           im['mips'])
    lstride = layb << smp
    ba = bytearray(b''.join(struct.pack('<I', w) for w in words))
    for asp, bm, lc, bl, nl in ranges:
        if asp != 2:
            continue
        for l in range(bl, bl + nl):
            for m in range(bm, bm + lc):
                wm, hm = img_mdim(im['w'], m), img_mdim(im['h'], m)
                pt = img_mpitch(model, im['w'], im['fmt'], m)
                moff = img_mip_off(model, im['w'], im['h'],
                                   im['fmt'], m)
                for sm in range(ns):
                    off = l * lstride + sm * layb + moff
                    for y in range(hm):
                        for x in range(wm):
                            s = off + y * pt + x * bpp_
                            ba[s:s + bpp_] = tb
    return [struct.unpack('<I', bytes(ba[4 * i:4 * i + 4]))[0]
            for i in range(len(words))]


def img_i2i_words(model, dst_words, src_words, im, regions):
    """apply I2I copy regions to a device-layout word image — the
    expected footprint after vkCmdCopyImage/BlitImage, computed from
    the two uploaded patterns (NOT the model's transfer path).
    regions = [(sx, sy, dx, dy, ew, eh)] pixel top-lefts + extent;
    every dst texel in each rect takes the src texel at the same
    (x,y) offset; pitch padding and untouched texels are unchanged."""
    _v, bpp = img_fmt_tables(model)
    bpp_ = bpp[im['fmt']]
    # MSAA: im['smp']=log2(samples); src and dst share the sample-planar
    # layout so each sample plane copies the rect independently at
    # layer*(layb<<smp) + sample*layb + mip_off (see img_clear_words).
    smp = im.get('smp', 0)
    ns = 1 << smp
    layb = img_layer_bytes(model, im['w'], im['h'], im['fmt'],
                           im['mips'])
    lstride = layb << smp
    db = bytearray(b''.join(struct.pack('<I', w) for w in dst_words))
    sb = bytearray(b''.join(struct.pack('<I', w) for w in src_words))
    for sx, sy, dx, dy, ew, eh in regions:
        for l in range(im['layers']):
            for m in range(im['mips']):
                wm, hm = img_mdim(im['w'], m), img_mdim(im['h'], m)
                pt = img_mpitch(model, im['w'], im['fmt'], m)
                moff = img_mip_off(model, im['w'], im['h'],
                                   im['fmt'], m)
                for sm in range(ns):
                    off = l * lstride + sm * layb + moff
                    for y in range(eh):
                        for x in range(ew):
                            s = off + (sy + y) * pt + (sx + x) * bpp_
                            d = off + (dy + y) * pt + (dx + x) * bpp_
                            db[d:d + bpp_] = sb[s:s + bpp_]
    return [struct.unpack('<I', bytes(db[4 * i:4 * i + 4]))[0]
            for i in range(len(dst_words))]


# §12.3 C/5b-r2: the CLEAR sessions — {vkfmt, image geometry, colour
# words, ranges} per variant; clear_oob carries three ranges that each
# violate one subresource rule -> DEVICE_LOST, no write.
F32_PI   = 0x40490FDB
F32_1E30 = 0x2E043787          # ~1e-30, lands in fp16 denormal range
F32_70K  = 0x4788AC80          # 70000.0 -> fp16 inf (> 65504)
F32_H    = 0x3F000000          # 0.5
F32_Q    = 0x3E800000          # 0.25
F32_TQ   = 0x3F400000          # 0.75
F32_ONE  = 0x3F800000          # 1.0

CLEAR_SESSIONS = {
    'clear_rgba8':   dict(vkfmt=37, w=16, h=16, mips=3, layers=2,
                          cw=[F32_H, F32_Q, F32_TQ, F32_ONE],
                          ranges=[(1, 1, 2, 1, 1)]),
    # §12.3 C/5a-r2: same session with the B2I upload and I2B
    # readback promoted to their *2 wire forms (the clear stays base)
    'clear_rgba8_c2': dict(vkfmt=37, w=16, h=16, mips=3, layers=2,
                           cw=[F32_H, F32_Q, F32_TQ, F32_ONE],
                           ranges=[(1, 1, 2, 1, 1)]),
    'clear_srgb':    dict(vkfmt=43, w=16, h=16, mips=3, layers=2,
                          cw=[F32_H, F32_Q, F32_TQ, F32_ONE],
                          ranges=[(1, 0, 1, 0, 2)]),
    'clear_rgba16f': dict(vkfmt=97, w=16, h=16, mips=3, layers=2,
                          cw=[F32_1E30, F32_70K, F32_H, F32_ONE],
                          ranges=[(1, 0, 3, 0, 1)]),
    'clear_r32f':    dict(vkfmt=100, w=16, h=16, mips=1, layers=1,
                          cw=[F32_PI, 0, 0, 0],
                          ranges=[(1, 0, 1, 0, 1)]),
    'clear_r32u':    dict(vkfmt=98, w=16, h=16, mips=1, layers=1,
                          cw=[0xFFFFFFFF, 0, 0, 0],
                          ranges=[(1, 0, 1, 0, 1)]),
    # sub-word + integer + BGRA clear coverage on the xfer XClrPat path
    # (the raster side already has gpos sessions for these formats):
    # R8_UNORM (vkfmt 9, 1 B/px) and R8G8_UNORM (vkfmt 16, 2 B/px) pack
    # several pixels per word; B8G8R8A8_UNORM (vkfmt 44) swaps the
    # stored R/B bytes; R8G8B8A8_UINT (vkfmt 41) keeps each channel's
    # low byte of the uint32 clear word (values >255 prove truncation).
    'clear_r8un':    dict(vkfmt=9, w=16, h=16, mips=2, layers=1,
                          cw=[F32_TQ, F32_Q, F32_H, F32_ONE],
                          ranges=[(1, 0, 1, 0, 1)]),
    'clear_rg8un':   dict(vkfmt=16, w=16, h=16, mips=2, layers=1,
                          cw=[F32_TQ, F32_Q, F32_H, F32_ONE],
                          ranges=[(1, 1, 1, 0, 1)]),
    'clear_bgra':    dict(vkfmt=44, w=16, h=16, mips=2, layers=1,
                          cw=[F32_H, F32_Q, F32_TQ, F32_ONE],
                          ranges=[(1, 0, 1, 0, 1)]),
    'clear_rgba8u':  dict(vkfmt=41, w=16, h=16, mips=1, layers=1,
                          cw=[0x11DE, 0x22AD, 0x33BE, 0x44EF],
                          ranges=[(1, 0, 1, 0, 1)]),
    # B8G8R8A8_SRGB (vkfmt 50): sRGB LUT encode on RGB AND the BGRA
    # channel-order swap together — the last attachable format without
    # a clear session.
    'clear_bgrasrgb': dict(vkfmt=50, w=16, h=16, mips=2, layers=1,
                           cw=[F32_H, F32_Q, F32_TQ, F32_ONE],
                           ranges=[(1, 1, 1, 0, 1)]),
    'clear_oob':     dict(vkfmt=37, w=16, h=16, mips=3, layers=2,
                          cw=[F32_H, F32_Q, F32_TQ, F32_ONE],
                          ranges=[(1, 0, 4, 0, 1), (1, 0, 1, 1, 2),
                                  (2, 0, 1, 0, 1)]),
    # §10.1 maxImageArrayLayers 2048: a 512-layer image parks layers[11:9]
    # in state[23:21] (aux[53:45] alone caps at 511).  The clear range sits
    # entirely above layer 255 so the high-3 storage and the layer-index
    # operand path are both exercised; the upload/readback staging still
    # walks every layer so untouched low layers stay distinguishable.
    'clear_rgba8_lyr512': dict(vkfmt=37, w=1, h=1, mips=1, layers=512,
                               cw=[F32_H, F32_Q, F32_TQ, F32_ONE],
                               ranges=[(1, 0, 1, 500, 12)]),
    # §12.3 depth clears ride the same CLEARI op: the descriptor
    # carries {depth fp32 bits, stencil} and the payload is the
    # 5-word ranges only; clear_ds_asp's COLOR aspect refuses the
    # record (the clear_oob gate shape: footprint keeps the init)
    'clear_d32':     dict(vkfmt=126, w=16, h=16, mips=3, layers=2,
                          dw=0x3F400000, st=0x5A,
                          ranges=[(2, 1, 2, 1, 1)]),
    'clear_d16':     dict(vkfmt=124, w=16, h=16, mips=1, layers=1,
                          dw=0x3E99999A, st=0,
                          ranges=[(2, 0, 1, 0, 1)]),
    'clear_ds_asp':  dict(vkfmt=126, w=16, h=16, mips=3, layers=2,
                          dw=0x3F400000, st=0x5A,
                          ranges=[(1, 0, 1, 0, 1)]),
}


# commit prediction for vkCreateComputePipelines: the 4a commit
# scanner mirrors g6lc_apu_shmod 1:1 (Fault -> VK_ERROR_UNKNOWN)
sys.path.insert(0, os.path.join(os.path.dirname(
    os.path.abspath(__file__)), 'shader'))
import spirv_scan                                   # noqa: E402
import spirv_model                                  # noqa: E402
import srgb_lut                                     # noqa: E402

rep_dbg = bool(os.environ.get('VN_REP_DBG'))


def spv_words(name):
    """Raw little-endian words of a 4a shader-corpus module."""
    p = os.path.join(os.path.dirname(os.path.abspath(__file__)),
                     'shader', 'corpus', name + '.spv')
    with open(p, 'rb') as f:
        data = f.read()
    return list(struct.unpack('<%dI' % (len(data) // 4), data))


class FrontModel(ObjectTable, PayloadMemory):
    """Mirror of g6lc_apu_vnfront's externally visible state."""

    SLOTS = 256
    CB_BUFS = 16
    FENCES = 16

    def __init__(self, model, asm, pay_words=PAY_WORDS, slots=None):
        self.m = model
        self.asm = asm
        self.pay_words = pay_words
        if slots is not None:
            self.SLOTS = slots
        self.reset()

    def reset(self):
        self.reset_objects()
        # ObjTab-V mirror: free slots come from a LIFO stack
        # (objmem POP/PUSH) falling back to a never-used bump cursor;
        # ctxorder tracks each context's live slots oldest->newest so
        # RESET_CTX / RETIRE_KIDS push frees in the RTL's
        # newest-first walk order
        # §5a G3b-iii: command buffers are PayMem-resident — slot ->
        # descriptor shadow; the physical image lives in self.pay
        # (desc words w0..w11, record/payload chunk chains)
        self.cbd = {}                          # slot -> desc shadow
        self.cbd_by_addr = {}                  # desc addr -> shadow
        # executor fence arena: vkCreateFence claims an index into
        # aux[7:0]; ObjTab slots are global, not per-kind
        self.falloc = [0] * self.FENCES
        self.pushed = 0
        self.fence_sig = 0
        self.fence_lost = 0
        self.pd_id = 0             # last ALLOC'd VkPhysicalDevice id
        self.outstanding = []                  # (fence_slot, pin slots)
        # §5a G3b-iii: submissions stalled on an unset CmdWaitEvents —
        # {need [(slot,gen)], st resume-state, s cbd slot, out
        # outstanding-index, done, lost}; a host vkSetEvent kicks them
        self._ev_holds = []
        self.work_hold = False                 # TB: gate work_ready_i
        # §7b/5a-ii: ShaderCore slot manager + module code shadow
        # G3b-ii: module pCode lives in ObjPay and ShaderCore slots
        # are a residency cache keyed by the module handle — the
        # shadow keeps only the words, keyed by {gen,slot}
        self.sh_code = {}                      # module handle -> pCode
        # COMPUTE-H1: pipeline handle -> specialized SPIR-V words.  The
        # RTL parks a {count,{constantID,value}*} ObjPay spec block and
        # points pipeline word[2] at it (pl_specb_q); the golden keeps the
        # folded module here instead — specialize() already validated the
        # SpecId/scalar profile, so this is the pipeline's effective code.
        self.pipe_spec = {}                    # pipeline handle -> words
        self.descriptor_sources = None         # opt-in host-only provenance
        self.ordered_quads = False
        # §7b/5a-ii: aperture pages.  `self.ap` may be bound to a
        # TransportModel so vgctl blobs and device memory share one
        # allocator; standalone runs use this bitmap.
        self.ap = None
        self.pg_pages = [0] * VGP_PAGES
        # §7b/§5a G3b-iii: ObjPay mirror — one bit per 64-word chunk
        # (int bitmap, bit i = chunk i) plus the next-fit cursor as a
        # bitmap-word index (g6lc_apu_objpay's cursor_q), plus a
        # sparse content image for the .pay expectations.  Chunk 0 is
        # reserved at init so no extent starts at word 0: aux[63:32]/
        # pool-chain parkings use 0 as the "none" sentinel.
        self.reset_payload()
        # G1c: work-port sequence per cbuf slot incl. internal
        # render-pass CLEAR items — filled by _disp_assembly_lost on a
        # live replay
        self.aux_work = {}
        # G1c: g6lc_apu_rast lazily ALLOC_PRIVs its 128 KiB scratch ring
        # on the first raster work item (CLEAR/DRAW) and never frees it
        self._rast_scr = False
        # §12.3 F5: sparse aperture mirror for descriptor records the
        # front writes (word-indexed); the tape mode binds self.ap to
        # the TransportModel and writes land there instead
        self.apm = {}

    # ---- §5a G3b-iii: command-buffer descriptor helpers -------------
    # The shadow dict keeps the cmdrec-visible fields; _cbd_sync
    # writes w0..w7 back into the PayMem image the way the RTL's
    # write-back descriptor cache leaves them.

    def _cbd_sync(self, d):
        for i, v in enumerate((d['flags'], d['count'], d['rech'],
                               d['rect'], d['row'], d['payh'],
                               d['payt'], d['ptop'])):
            self.pay[d['addr'] + i] = v & 0xFFFFFFFF

    def _cb_freechains(self, d):
        """FREE both chunk chains, head-first (cmdrec fr_head walk).

        A fitted payload extent has w0[31] set and its word count at
        w1.  Standard chunks free CB_CHUNK words."""
        for head in (d['rech'], d['payh']):
            c = head
            while c:
                w0 = self.pay.get(c, 0) & 0xFFFFFFFF
                nxt = w0 & 0x7FFFFFFF
                if w0 & 0x80000000:
                    sz = self.pay.get(c + 1, CB_CHUNK) & 0xFFFFFFFF
                else:
                    sz = CB_CHUNK
                self.pay_free(c, sz)
                c = nxt
        d['rech'] = d['rect'] = d['row'] = 0
        d['payh'] = d['payt'] = d['ptop'] = 0
        d['count'] = 0
        d['recs'] = []

    def _cb_begin(self, d, flags, ew=None):
        """cmdrec BEGIN: free old chains, ALLOC one record chunk, set
        the recording flags; -> status.  `ew` collects emitted
        (addr, word) PayMem writes (chunk clears/links/records/
        payloads — descriptor words are write-back cached, never
        emitted)."""
        self._cb_freechains(d)
        nc = self.pay_alloc(CB_CHUNK)
        if nc is None:
            return 'FULL'
        self.pay[nc] = 0                       # link word cleared
        if ew is not None:
            ew.append((nc, 0))
        d['flags'] = (d['flags'] & (1 << CBF_SECONDARY)) | \
                     (1 << CBF_REC) | (flags & 0x38)
        d['rech'] = d['rect'] = nc
        d['row'] = 1
        self._cbd_sync(d)
        return 'OK'

    def _cb_reset(self, d):
        """cmdrec RESET: free both chains, flags keep only SECONDARY."""
        self._cb_freechains(d)
        d['flags'] &= 1 << CBF_SECONDARY
        self._cbd_sync(d)

    def _cb_append(self, d, recd, pwords, ew=None):
        """cmdrec APPEND mirror: record-chunk grow on row overflow,
        payload chunks that never straddle, imm[7] = absolute payload
        base; -> 'OK'/'FULL'/'PAY_FULL'."""
        def ew_(a, w):
            if ew is not None:
                ew.append((a, w & 0xFFFFFFFF))
        if not (d['flags'] & (1 << CBF_REC)):
            return 'NOT_RECORDING'
        nw = len(pwords)
        # Host replay metadata only; sess_rec_words retains the fixed RTL ABI.
        recd['payload_words'] = nw
        if d['rect'] == 0 or d['row'] > CB_REC_ROWS:
            nc = self.pay_alloc(CB_CHUNK)
            if nc is None:
                return 'FULL'
            self.pay[nc] = 0
            ew_(nc, 0)
            if d['rect'] == 0:
                # no chain yet (shouldn't happen under RECORDING —
                # BEGIN always plants the head) — start one
                d['rech'] = nc
            else:
                self.pay[d['rect']] = nc       # tail link
                ew_(d['rect'], nc)
            d['rect'] = nc
            d['row'] = 1
        if nw:
            # a standard chunk holds CB_CHUNK-1 data words (w0 is the
            # link).  A larger payload is one fitted extent: w0[31]
            # marks it, w1 is the allocated size, data starts at w2.
            fitted = nw > CB_CHUNK - 1
            if fitted or d['payt'] == 0 or \
                    d['ptop'] + nw > d['payt'] + CB_CHUNK:
                asz = (((nw + 2 + 63) // 64) * 64) if fitted \
                    else CB_CHUNK
                pnc = self.pay_alloc(asz)
                if pnc is None:
                    return 'PAY_FULL'
                if fitted:
                    self.pay[pnc] = 0x80000000
                    self.pay[pnc + 1] = asz
                    ew_(pnc, 0x80000000)
                    ew_(pnc + 1, asz)
                    data = pnc + 2
                else:
                    self.pay[pnc] = 0
                    ew_(pnc, 0)
                    data = pnc + 1
                if d['payt']:
                    old = self.pay.get(d['payt'], 0) & 0xFFFFFFFF
                    link = (old & 0x80000000) | pnc
                    self.pay[d['payt']] = link
                    ew_(d['payt'], link)
                else:
                    d['payh'] = pnc
                d['payt'] = pnc
                d['ptop'] = data
            recd['imm'][7] = d['ptop']         # absolute word addr
            for i, w in enumerate(pwords):
                self.pay[d['ptop'] + i] = w & 0xFFFFFFFF
                ew_(d['ptop'] + i, w)
            d['ptop'] += nw
        # the record row lives at rect + row*16; keep the image true —
        # the same packed apu_cmdrec_rec_t order the .exp record check
        # uses (w0 spare, w1..8 imm, w9 kind bytes, w10..13 handle,
        # w14 flags, w15 ctype)
        base = d['rect'] + d['row'] * 16
        rw = sess_rec_words(recd)
        for i, w in enumerate(rw):
            self.pay[base + i] = w & 0xFFFFFFFF
            ew_(base + i, w)
        d['count'] += 1
        d['row'] += 1
        d['recs'].append(recd)
        self._cbd_sync(d)
        return 'OK'

    def _cb_unlink(self, d, pool_hnd):
        """vnfront's per-buffer free: w10/w11 doubly-linked unlink
        (prev.next := next / arg-pool head := next; next.prev :=
        prev).  `pool_hnd` is the call-site pool handle — vkFree's
        argument, or the descriptor's recorded pool on reap paths."""
        prv = self.pay.get(d['addr'] + CBD_PPREV, 0)
        nxt = self.pay.get(d['addr'] + CBD_PNEXT, 0)
        if prv:
            self.pay[prv + CBD_PNEXT] = nxt
        else:
            st2, _ps2, pe = self.resolve(pool_hnd,
                                         KIND['VkCommandPool'])
            if st2 == 'OK':
                pe['aux'] = (pe['aux'] & 0xFFFFFFFF) | (nxt << 32)
        if nxt:
            self.pay[nxt + CBD_PPREV] = prv

    def _cb_retire(self, s, e, pool_hnd=0):
        """§5a G3b-iii: RESET the descriptor, unlink from the pool
        chain, FREE the block — the RESET_CTX reap does the same."""
        cbd = (e['aux'] >> 32) & 0xFFFFFFFF
        d = self.cbd.pop(s, None)
        if d is None:
            d = self.cbd_by_addr.pop(cbd, None)
        else:
            self.cbd_by_addr.pop(d['addr'], None)
        self.aux_work.pop(s, None)
        if d is None or cbd == 0:
            return
        self._cb_freechains(d)
        self._cb_unlink(d, pool_hnd or d['pool'])
        self.pay_free(d['addr'], CBD_WORDS)

    # ---- G3b-ii: module code shadow + ObjTab pins --------------------
    # ShaderCore residency is an invisible eight-slot cache — the
    # .exp state never names a slot, so the shadow keeps only the
    # parked pCode words, keyed by the module's ObjTab handle.  A
    # pipeline create/destroy PINs/UNPINs the module entry so a
    # RETIRE_LAZY'd module stays materialized (zombie) until the last
    # pin drops, matching the ObjTab pad7 semantics.
    def sh_scan_h(self, hnd):
        """-> the commit-scan result for module handle, or None on a
        fault (pipeline create + the module-create FILL both re-run
        the scan)."""
        try:
            sc = spirv_scan.Scanner(list(self.sh_code.get(hnd, [])),
                native_spec_ops=self.descriptor_sources is not None,
                ordered_quads=self.ordered_quads)
            sc.scan()
            return sc
        except spirv_scan.Fault:
            return None

    def pin(self, hnd):
        """ObjTab PIN mirror -> status."""
        st, s, e = self.resolve(hnd, 0, allow_zomb=True)
        if st != 'OK':
            return st
        e['pins'] = min(e['pins'] + 1, 0xFF)
        return 'OK'

    def unpin(self, hnd):
        """ObjTab UNPIN mirror -> (status, zdone_entry).  A zombie's
        last pin runs the retire sequence and reports ZDONE; the
        caller frees the module's parked pCode extent."""
        st, s, e = self.resolve(hnd, 0, allow_zomb=True)
        if st != 'OK':
            return st, None
        if e['zomb'] and e['pins'] <= 1:
            e['pins'] = 0
            if e['parent'] >= 0 and self.ent[e['parent']] is not None:
                self.ent[e['parent']]['refcnt'] -= 1
            self._free_slot(s, e)
            return 'ZDONE', e
        e['pins'] = max(e['pins'] - 1, 0)
        return 'OK', None

    def retire_lazy(self, idv, kind):
        """RETIRE_LAZY mirror -> (status, slot, zombied).  The
        directory id dies now; a pinned entry survives as a zombie
        until its last UNPIN (that UNPIN's cpl carries the entry for
        the extent free), an unpinned one retires plainly."""
        st, s, e = self.resolve(idv, kind)
        if st != 'OK':
            return st, s, False
        if e['refcnt']:
            return 'BUSY_CHILDREN', s, False
        if e['pins']:
            self.idmap.pop(e['id'], None)
            e['id'] = 0
            e['zomb'] = 1
            return 'OK', s, True
        if e['parent'] >= 0 and self.ent[e['parent']] is not None:
            self.ent[e['parent']]['refcnt'] -= 1
        self._free_slot(s, e)
        return 'OK', s, False

    def _gpipe_build(self, idv, pay, par, out):
        """G1c/G2a mirror of vnfront's StGp* graphics-pipeline element
        parse.  `pay` is the staged keep words of element 0 in vk.xml
        decode order (stageCount, {stage,module}*stageCount,
        pVertexInput presence, nbind + {binding,stride,inputRate},
        nattr + {loc,binding,fmt,offset}, pIA presence + topology,
        pViewportState presence + viewportCount + pViewports ARRAY
        count + six VkViewport floats + scissorCount + pScissors
        ARRAY count + four VkRect2D ints — the ARRAY keeps stage 0
        when the pointers are NULL, i.e. dynamic viewport/scissor,
        pRS presence + cullMode + frontFace, pDepthStencilState
        presence + {dte,dwr,dcmp,sten}, pColorBlendState presence +
        attachmentCount + per-attachment
        {en,srcC,dstC,opC,srcA,dstA,opA,mask} + blendConstants(4w),
        pDynamicState presence + count + ids, layout id).  Success
        allocs the object, parks the 44-word ObjPay state block and
        sets aux = {pay_base[31:16], gfx[6], fs[5:3], vs[2:0]} +
        {layout gen,slot} in the hi word.  -> True on success; on
        failure the first error is latched into out['result']."""
        def fail():
            if os.environ.get('VN_GP_DBG'):
                print('GP_FAIL paylen=%d cur=%d result=%X' %
                      (len(pay), cur[0], VK_ERR_UNKNOWN), file=sys.stderr)
                print('  pay=%s' % ' '.join(
                    '%d:%08x' % (i, x & 0xFFFFFFFF)
                    for i, x in enumerate(pay)), file=sys.stderr)
            out['result'] = VK_ERR_UNKNOWN
            return False
        cur = [0]

        def nx():
            w = pay[cur[0]] if cur[0] < len(pay) else 0
            cur[0] += 1
            return w & 0xFFFFFFFF

        if nx() != 2:                        # stageCount: {VS, FS}
            return fail()
        if nx() != 1:                        # stage 0 = VERTEX
            return fail()
        m0 = nx() | (nx() << 32)
        if nx() != 0x10:                     # stage 1 = FRAGMENT
            return fail()
        m1 = nx() | (nx() << 32)
        if nx() == 0:                        # pVertexInputState
            return fail()
        nb = nx()
        if nb > 16:                          # 0 legal: builtin-only VS
            return fail()
        bnds = []
        for _i in range(nb):
            b, stw, rate = nx(), nx(), nx()
            if b > 15 or rate > 1:           # G2a: INSTANCE rate ok
                return fail()
            bnds.append((b, stw, rate))
        na = nx()
        if na > 8:                           # 0 legal: no attribute gather
            return fail()
        atrs = []
        for _i in range(na):
            loc, b, fmt, off = nx(), nx(), nx(), nx()
            if loc > 7 or b > 15 or off > 2047 or fmt not in VATTR_OK:
                return fail()
            atrs.append((loc, b, fmt, off))
        if nx() == 0:                        # pInputAssemblyState
            return fail()
        topo = nx()
        if topo > 5:                         # POINT..TRIANGLE_FAN
            return fail()
        rst = 1 if nx() else 0               # primitiveRestartEnable
        # static viewport/scissor: pViewportState pres, viewportCount,
        # pViewports ARRAY count (0 when NULL — dynamic state), the
        # six VkViewport floats, scissorCount, pScissors ARRAY count,
        # the four VkRect2D ints.  Record w34..43 bake the values;
        # w25[17:16] mark them valid only when the matching dynamic
        # state is absent.
        vp = [0] * 6
        scw = [0] * 4
        vpa = spa = 0
        if nx() != 0:                        # pViewportState pres
            if nx() != 1:                    # viewportCount (maxVps=1)
                return fail()
            nv = nx()
            if nv > 1:
                return fail()
            if nv:
                vpa = 1
                vp = [nx() for _ in range(6)]
            if nx() != 1:                    # scissorCount
                return fail()
            nsc = nx()
            if nsc > 1:
                return fail()
            if nsc:
                spa = 1
                scw = [nx() for _ in range(4)]
        if nx() == 0:                        # pRasterizationState
            return fail()
        dcl = 1 if nx() else 0               # depthClampEnable
        rsd = 1 if nx() else 0               # rasterizerDiscardEnable
        poly = nx()                          # VkPolygonMode FILL/LINE/POINT
        if poly > 2:
            return fail()
        cull = nx()
        if cull > 3:
            return fail()
        ff = nx()
        if ff > 1:
            return fail()
        dbe = 1 if nx() else 0               # depthBiasEnable
        dbc, dbk, dbs = nx(), nx(), nx()     # constant, clamp, slope
        lw = nx()                            # lineWidth f32 bits
        # optional multisample state; absent -> every field 0.  The kept
        # staged words are {rasterizationSamples, sampleShadingEnable,
        # alphaToCoverageEnable, alphaToOneEnable} in vk.xml order —
        # minSampleShading and pSampleMask are wire-consumed, not staged.
        msaa = ssh = a2c = a2o = 0
        if nx() != 0:                        # pMultisampleState pres
            ms = nx()                        # rasterizationSamples
            if ms not in (1, 2, 4):          # VK_SAMPLE_COUNT_*_BIT
                return fail()
            ssh = 1 if nx() else 0           # sampleShadingEnable
            a2c = 1 if nx() else 0           # alphaToCoverageEnable
            a2o = 1 if nx() else 0           # alphaToOneEnable
            msaa = {1: 0, 2: 1, 4: 2}[ms]
        # optional depth/stencil state; absent -> every field 0
        dte = dwr = dcmp = dbn = sten = 0
        sfo = [0, 0, 0, 0]                   # front fail/pass/dfail/cmp
        sbo = [0, 0, 0, 0]
        sfm = [0, 0, 0]                      # front cmpMask/wrMask/ref
        sbm = [0, 0, 0]
        dbmin = dbmax = 0
        if nx() != 0:                        # pDepthStencilState pres
            dte = 1 if nx() else 0
            dwr = 1 if nx() else 0
            dcmp = nx()
            if dcmp > 7:
                return fail()
            dbn = 1 if nx() else 0           # depthBoundsTestEnable
            sten = 1 if nx() else 0          # stencilTestEnable
            for ops, masks in ((sfo, sfm), (sbo, sbm)):
                for k in range(4):
                    ops[k] = nx()
                    if ops[k] > 7:
                        return fail()
                for k in range(3):
                    masks[k] = nx() & 0xFF
            dbmin, dbmax = nx(), nx()
        # optional colour-blend state (up to 8 attachments — the widened
        # ca[7:0] path carries blend states for att0..7 at w26..29/w57..60)
        blends = []
        bconst = [0, 0, 0, 0]
        natt = 0
        loe = lop = 0
        if nx() != 0:                        # pColorBlendState pres
            loe = 1 if nx() else 0           # logicOpEnable
            lop = nx()                       # logicOp CLEAR..SET
            if lop > 15:
                return fail()
            natt = nx()
            if natt > 8:
                return fail()
            for _a in range(natt):
                en = 1 if nx() else 0
                srcC, dstC, opC = nx(), nx(), nx()
                srcA, dstA, opA = nx(), nx(), nx()
                mask = nx()
                if (srcC > 14 or dstC > 14 or opC > 4 or srcA > 14 or
                        dstA > 14 or opA > 4 or mask > 15):
                    return fail()
                blends.append(((mask & 0xF) << 27) |
                              ((opA & 7) << 24) | ((dstA & 0x1F) << 19) |
                              ((srcA & 0x1F) << 14) | ((opC & 7) << 11) |
                              ((dstC & 0x1F) << 6) | ((srcC & 0x1F) << 1) |
                              en)
            for _a in range(4):
                bconst[_a] = nx()
        # G2a: optional dynamic state — BLEND_CONSTANTS(4) marks the
        # constants dynamic; VIEWPORT(0)/SCISSOR(1) clear the static
        # bake flags for the record
        bcdyn = vpdyn = scdyn = 0
        dynmask = 0
        _DYN_BITS = {
            0: 0, 1: 1, 2: 2, 3: 3, 4: 4, 5: 5, 6: 6, 7: 7, 8: 8,
            1000267000: 9, 1000267001: 10, 1000267002: 11,
            1000267003: 0, 1000267004: 1, 1000267005: 12,
            1000267006: 13, 1000267007: 14, 1000267008: 15,
            1000267009: 16, 1000267010: 17, 1000267011: 18,
            1000377001: 19, 1000377002: 20, 1000377004: 21,
            1000259000: 22,
        }
        if nx() != 0:                        # pDynamicState presence
            ndyn = nx()
            for _a in range(ndyn):
                w = nx()
                if w in _DYN_BITS:
                    dynmask |= 1 << _DYN_BITS[w]
                if w == 4:
                    bcdyn = 1
                elif w in (0, 1000267003):
                    vpdyn = 1
                elif w in (1, 1000267004):
                    scdyn = 1
        lid = nx() | (nx() << 32)            # pipeline layout id
        sp = nx()                            # declared subpass (0..3)
        if sp > 3:
            return fail()
        # G3b-ii StGpModL/C: VS then FS — ObjTab LOOKUP the module,
        # FILL residency (the commit scan re-runs on the parked
        # pCode), then ObjTab PIN for the pipeline's lifetime
        refs = []
        mh = [None, None]
        mc = [0, 0]
        fsm = 0
        fdep = flate = 0
        for si, (em, mod) in enumerate(((0, m0), (4, m1))):
            mst, ms, me = self.resolve(mod, KIND['VkShaderModule'])
            mhnd = ((me['gen'] << 16) | ms) if mst == 'OK' else None
            sc = self.sh_scan_h(mhnd) if mhnd is not None else None
            if sc is None or sc.em != em:
                for rh in reversed(refs):
                    self.unpin(rh)
                return fail()
            if self.pin(mhnd) != 'OK':
                for rh in reversed(refs):
                    self.unpin(rh)
                return fail()
            refs.append(mhnd)
            mh[si] = mhnd
            mc[si] = (me['aux'] >> 32) & 0xFFFFFFFF
            if em == 4:
                fsm = sc.in_mask
                fdep = 1 if sc.wr_fdepth else 0
                flate = 1 if (sc.wr_fdepth or sc.has_kill) else 0
        lst, ls, le = self.resolve(lid, KIND['VkPipelineLayout'])
        if lst != 'OK':
            for rh in reversed(refs):
                self.unpin(rh)
            return fail()
        pbase = self.pay_alloc(GP_PAY_WORDS)
        st, h, s = (0, 0, 0)
        if pbase is not None:
            st, h, s = self.alloc(idv, KIND['VkPipeline'], par)
        if pbase is None or st != 'OK':
            if pbase is not None:
                self.pay_free(pbase, GP_PAY_WORDS)
            for rh in reversed(refs):
                self.unpin(rh)
            return fail()
        # word0 bit1 is the semantic front_ccw flag (1 = CCW); the
        # staged keep word is the raw VkFrontFace enum (CCW=0, CW=1)
        words = [((fsm & 0xFF) << 24) | ((topo & 0xFF) << 16) |
                 ((na & 0xF) << 12) | ((nb & 0x1F) << 7) |
                 (rst << 6) | (fdep << 5) | (flate << 4) |
                 ((cull & 3) << 2) | (((ff & 1) ^ 1) << 1) | 1]
        for i in range(16):
            if i < nb:
                b, stw, rate = bnds[i]
                words.append(((rate & 1) << 21) | (1 << 20) |
                             (b << 16) | (stw & 0xFFFF))
            else:
                words.append(0)
        for i in range(8):
            if i < na:
                loc, b, fmt, off = atrs[i]
                words.append((1 << 31) | (loc << 24) | (b << 20) |
                             (fmt << 12) | (off & 0xFFF))
            else:
                words.append(0)
        # w25 (vnfront gp_pay_w): {bary[31], a2o[30], a2c[29], ssh[28],
        #   msaa[27:26], lop[22:19], loe[18], sc_static[17],
        #   vp_static[16], dcl[15], natt[14:12], rsd[11], poly[10:9],
        #   sten[8], dbe[7], dcmp[6:4], dbn[3], bcdyn[2], dwr[1], dte[0]}
        words.append((a2o << 30) | (a2c << 29) | (ssh << 28) |
                     (msaa << 26) |
                     ((lop & 0xF) << 19) | (loe << 18) |
                     ((spa and not scdyn) << 17) |
                     ((vpa and not vpdyn) << 16) | (dcl << 15) |
                     ((natt & 7) << 12) | (rsd << 11) | ((poly & 3) << 9) |
                     (sten << 8) | (dbe << 7) | ((dcmp & 7) << 4) |
                     (dbn << 3) | (bcdyn << 2) | (dwr << 1) | dte)
        for i in range(4):
            # absent state defaults to {en=0, mask=0xF} like the RTL
            words.append(blends[i] if i < natt else 0x78000000)
        for i in range(4):
            words.append(bconst[i])
        words += vp + scw                   # w34..43
        # w44/46 = VS/FS module ObjTab handle; w45/47 = the module's
        # parked pCode {chunk,words} — cmdexec re-FILLs residency
        # from them after an eviction
        words += [mh[0] & 0xFFFFFFFF, mc[0],
                  mh[1] & 0xFFFFFFFF, mc[1]]
        # w48..56: depth bias {const, clamp, slope}, stencil front
        # {ref,wr,cmp masks} + {cmp,pass,dfail,fail ops}, back pair,
        # depth bounds {min, max}
        def ops_w(o):
            return (o[3] << 9) | (o[1] << 6) | (o[2] << 3) | o[0]

        def msk_w(m):
            return (m[2] << 16) | (m[1] << 8) | m[0]
        words += [dbc, dbk, dbs, msk_w(sfm), ops_w(sfo),
                  msk_w(sbm), ops_w(sbo), dbmin, dbmax]
        # w57..60: colour blend states for attachments 4..7 — the
        # 8-colour-attachment extension tail (w26..29 carry att0..3).
        # Unused slots stay blend-disabled 0x78000000 like the RTL's
        # '{8{32'h7800_0000}} gp_blend_q default.
        for i in range(4, 8):
            words.append(blends[i] if i < natt else 0x78000000)
        # w61: 24-bit per-field dynamic state mask (P4 Vulkan 1.4)
        words.append(dynmask & 0xFFFFFF)
        # w62..69: vertex attributes 8..15
        for i in range(8, 16):
            if i < na:
                loc, b, fmt, off = atrs[i]
                words.append((1 << 31) | ((loc & 0xF) << 24) | (b << 20) |
                             (fmt << 12) | (off & 0xFFF))
            else:
                words.append(0)
        # w70: static VkPipelineRasterizationStateCreateInfo.lineWidth
        # f32 bits — seeds rd_q.line_width at pipeline bind (dynamic
        # VK_DYNAMIC_STATE_LINE_WIDTH overrides via dyn_lw_q)
        words.append(lw)
        assert len(words) == GP_PAY_WORDS
        for i, w in enumerate(words):
            self.pay[pbase + i] = w
            out['payw'].append((pbase + i, w))
        # aux[31:0] = {ObjPay block chunk[15:0], 6'h0, subpass[1:0]@9:8,
        #              1'h0, gfx=1[6], 6'h0} — mirrors vnfront's
        # auxlo_val_q; cmdexec matches aux[9:8] against the active
        # subpass at draw assembly (StDsPipeCpl)
        self.setaux(h, 0xFFFF_FFFF,
                    (((pbase >> 6) & 0xFFFF) << 16) | ((sp & 3) << 8) |
                    0x40)
        self.setauxhi(h, (le['gen'] << 16) | ls)
        return True

    def pg_alloc(self, nbytes, priv=False):
        """vgpages first-fit ALLOC -> window-relative byte base.
        `priv` selects the device-private arena above the guest
        window (APU_VGPAGES_OP_ALLOC_PRIV)."""
        pages = (nbytes + VGP_PAGE - 1) // VGP_PAGE
        if self.ap is not None:
            base_w = self.ap.ap_alloc(nbytes, priv=priv)
            return None if base_w < 0 else base_w * 4
        lo = VGP_GUEST_PAGES if priv else 0
        hi = VGP_PAGES if priv else VGP_GUEST_PAGES
        run = start = 0
        for i in range(lo, hi):
            u = self.pg_pages[i]
            if u == 0:
                if run == 0:
                    start = i
                run += 1
                if run == pages:
                    for j in range(start, start + pages):
                        self.pg_pages[j] = 1
                    return start * VGP_PAGE
            else:
                run = 0
        return None

    def pg_free(self, byte_base, nbytes):
        if self.ap is not None:
            self.ap.ap_free(byte_base // 4, nbytes)
            return
        b = byte_base // VGP_PAGE
        for j in range(b, b + (nbytes + VGP_PAGE - 1) // VGP_PAGE):
            self.pg_pages[j] = 0

    def pg_alloc_hi(self, nbytes, excl=(0, 0)):
        """§12.3 3d-d: vgpages ALLOC_HI — top-down first-fit inside
        the guest window, skipping every candidate that overlaps the
        byte exclusion [excl[0], excl[1]) (equal ends = none).  The
        bind-time DEVBACKED placement; None -> FULL."""
        pages = (nbytes + VGP_PAGE - 1) // VGP_PAGE
        if self.ap is not None:
            base_w = self.ap.ap_alloc_hi(nbytes, excl)
            return None if base_w < 0 else base_w * 4
        el, eh = excl
        for s in range(VGP_GUEST_PAGES - pages, -1, -1):
            if s * VGP_PAGE < eh and el < (s + pages) * VGP_PAGE:
                continue
            if not any(self.pg_pages[s:s + pages]):
                for j in range(s, s + pages):
                    self.pg_pages[j] = 1
                return s * VGP_PAGE
        return None

    # ---- §12.3 F5: descriptor memory path --------------------------------
    DESC_BYTES = 32

    def apw32(self, out, addr, w):
        """Front ap-port write mirror: the aperture word at a byte
        address, plus a .pay tag-3 expectation for the TB."""
        w &= 0xFFFFFFFF
        if self.descriptor_sources is not None:
            self.descriptor_sources.pop(addr & ~31, None)
        self.apm[addr >> 2] = w
        if self.ap is not None:
            self.ap.ap[addr >> 2] = w
        out['apw'].append((addr, w))

    def apr64(self, addr):
        """Read two aperture words (the copy path's source beats)."""
        if self.ap is not None:
            return (self.ap.ap[addr >> 2] |
                    (self.ap.ap[(addr >> 2) + 1] << 32))
        return (self.apm.get(addr >> 2, 0) |
                (self.apm.get((addr >> 2) + 1, 0) << 32))

    def dset_dead(self, de):
        """StRsvPoolC/StRsvLayC mirror: the set's recorded pool
        {gen,slot} must still resolve with the mint-time epoch and the
        layout {gen,slot} must still be live.  Returns (dead, lay_ent).
        """
        ph = de['size'] & 0xFFFFFFFF
        ps = ph & 0xFFFF
        pe = self.ent[ps] if ps < self.SLOTS else None
        dead = not (pe is not None and
                    pe['kind'] == KIND['VkDescriptorPool'] and
                    pe['gen'] == (ph >> 16) & 0xFFFF and
                    (pe['state'] & 0xFFFF) == (de['state'] & 0xFFFF))
        snapshot = de.get('native_layout')
        if snapshot is not None:
            return dead, snapshot
        lh = (de['aux'] >> 32) & 0xFFFFFFFF
        ls = lh & 0xFFFF
        le = self.ent[ls] if ls < self.SLOTS else None
        dead = dead or not (le is not None and
                            le['kind'] == KIND['VkDescriptorSetLayout']
                            and le['gen'] == (lh >> 16) & 0xFFFF)
        return dead, le

    def lay_rows(self, le):
        """-> [{binding,type,count,off,dyn,dynbase}] from the layout's
        ObjPay row table (word0 = nbind header)."""
        if le is None:
            return []
        if 'native_rows' in le:
            return [dict(row) for row in le['native_rows']]
        base = ((le['aux'] >> 48) & 0xFFFF) << 6
        nbind = self.pay.get(base, 0) & 0xFFFF
        rows = []
        for j in range(nbind):
            w0 = self.pay.get(base + 1 + 2 * j, 0)
            w1 = self.pay.get(base + 2 + 2 * j, 0)
            rows.append({'binding': ((w0 >> 24) & 0xFF) |
                                    (((w1 >> 24) & 0xFF) << 8),
                         'type': (w0 >> 16) & 0xFF,
                         'count': w0 & 0xFFFF,
                         'off': (w1 >> 12) & 0xFFF,
                         'dyn': (w1 >> 11) & 1,
                         'dynbase': w1 & 0xF,
                         'immutable': bool(w1 & (1 << 10)),
                         'sampler_base': self.pay.get(base + 1 + 2 * nbind + j, 0)
                                         + base if w1 & (1 << 10) else 0})
        return rows

    def lay_row(self, le, binding):
        """StRowSc mirror: the row whose binding number matches."""
        for r in self.lay_rows(le):
            if r['binding'] == (binding & 0xFFFF):
                return r
        return None

    @staticmethod
    def _buf_typ(t):
        return t in (6, 7, 8, 9)

    @staticmethod
    def _img_typ(t):
        """§12.3 C/5b: types staging VkDescriptorImageInfo."""
        return t <= 3

    @staticmethod
    def _tex_typ(t):
        """§12.3 texel-buffer types staging pTexelBufferView (a
        VkBufferView u64 handle per element)."""
        return t in (4, 5)

    def _upd_stride(self, t):
        if self._buf_typ(t):
            return 6
        if self._img_typ(t):
            return 5
        if self._tex_typ(t):
            return 2
        return 0

    def _upd_elem(self, out, stg, sbase, row, idx, dtype, pay):
        """Mirror StUpdInfo..StUpdElemCk: one 32-byte record write at
        set_base + (off + idx)*32.  `stg` is the staged-word cursor of
        this element's info.  Returns the element's poison contribution
        (1 = failed buffer/image-descriptor write)."""
        rec_addr = sbase + ((row['off'] + idx) << 5)
        immutable = row.get('immutable', False)
        if immutable and dtype == 0:
            return 0
        elok = 0
        source = None
        eb = esz = mh = 0
        texdid = 0
        iw = [0] * 5
        if self._img_typ(dtype):
            # §12.3 C/5b: staged VkDescriptorImageInfo {sampler u64,
            # imageView u64, imageLayout u32} — mirrors
            # StUpdImgRd/Go/VC/IC/MW/MC/SC
            smp = pay[stg] | (pay[stg + 1] << 32)
            vw = pay[stg + 2] | (pay[stg + 3] << 32)
            if dtype == 0:                     # SAMPLER only
                sst, _ss, se = self.resolve(smp, KIND['VkSampler'])
                if sst == 'OK':
                    elok = 1
                    iw[3] = se['aux'] & 0xFFFFFFFF
                    iw[4] = (se['aux'] >> 32) & 0xFFFFFFFF
            else:
                vst, _vs, ve = self.resolve(vw, KIND['VkImageView'])
                if vst == 'OK':
                    va = ve['aux']
                    islot = va & 0xFFFF
                    bm = (va >> 28) & 0xF
                    ie = self.ent[islot] if 0 <= islot < self.SLOTS \
                        else None
                    need = 0x008 if dtype == 3 else 0x004
                    if (ie is not None and
                            ie['kind'] == KIND['VkImage'] and
                            ((ie['aux'] >> 54) & need) == need and
                            0 <= ie.get('bind_mem', -1) < self.SLOTS):
                        me = self.ent[ie['bind_mem']]
                        if me is None or \
                                me['gen'] != ie.get('bind_mgen', 0):
                            me = None     # bound generation recycled
                        iw_ = ie['aux'] & 0xFFFF
                        ih_ = (ie['aux'] >> 16) & 0xFFFF
                        did = (ie['aux'] >> 32) & 0xFF
                        nm = (ie['aux'] >> 40) & 0x1F
                        lay = (ie['state'] & 0x7FFFF) << 6
                        off = pit = 0
                        acc = 0
                        wm = hm = 1
                        for mm in range(nm):
                            pt = img_mpitch(self.m, iw_, did, mm)
                            if mm == bm:
                                off, pit = acc, pt
                                wm, hm = (img_mdim(iw_, mm),
                                          img_mdim(ih_, mm))
                            acc += pt * img_mdim(ih_, mm)
                        if (me is not None and
                                me['kind'] == KIND['VkDeviceMemory']
                                and (me['aux'] >> 32) & 0xFFFFFFFF
                                != UNBACKED):
                            # baseLayer[10:0]={va[61],va[45:36]},
                            # layerCount[11:0]={va[63:62],va[55:46]}.
                            bl = ((va >> 36) & 0x3FF) | ((va >> 61 & 1) << 10)
                            ac = ((va >> 46) & 0x3FF) | ((va >> 62 & 3) << 10)
                            # §12.3 3d-d: the record carries the memory
                            # handle {gen,slot} and the resource offset
                            # (bind_off + layer/mip base) — the LSU
                            # resolves the aperture base at fetch time
                            mh = ((me['gen'] & 0xFFFF) << 16) | \
                                ie['bind_mem']
                            eb = ((ie.get('bind_off', 0) & 0xFFFFFFFF)
                                  + bl * lay + off) & 0xFFFFFFFF
                            esz = (ac * lay - off) & 0xFFFFFFFF
                            iw[0] = (wm << 16) | dtype
                            iw[1] = ((((va >> 56) & 3) << 4 |
                                      (va >> 32) & 0xF) << 24) | \
                                (did << 16) | hm
                            iw[2] = (((va >> 16) & 0xFFF) << 16) | ac
                            if dtype != 1 or immutable:
                                elok = 1
                            else:
                                sst, _ss, se = self.resolve(
                                    smp, KIND['VkSampler'])
                                if sst == 'OK':
                                    elok = 1
                                    iw[3] = se['aux'] & 0xFFFFFFFF
                                    iw[4] = (se['aux'] >> 32) \
                                        & 0xFFFFFFFF
        elif self._buf_typ(dtype):
            buf = pay[stg] | (pay[stg + 1] << 32)
            off = pay[stg + 2] | (pay[stg + 3] << 32)
            rng = pay[stg + 4] | (pay[stg + 5] << 32)
            bst, bs, be = self.resolve(buf, KIND['VkBuffer'])
            if bst == 'OK' and 0 <= be.get('bind_mem', -1) < \
                    self.SLOTS and self.ent[be['bind_mem']] is not None:
                me = self.ent[be['bind_mem']]
                bsz = be['size'] & 0xFFFFFFFF
                boff = be['bind_off'] & 0xFFFFFFFF
                mbase = (me['aux'] >> 32) & 0xFFFFFFFF
                WHOLE = 0xFFFFFFFFFFFFFFFF
                rng_eff = bsz - off if rng == WHOLE else rng
                if me['kind'] == KIND['VkDeviceMemory'] and not (
                        # §12.3 3d-d: the bound generation must still
                        # own the slot; §12.3 C: unbacked fails
                        me['gen'] != be.get('bind_mgen', 0) or
                        mbase == UNBACKED or
                        off > bsz or rng_eff > bsz - off or
                        boff + off + rng_eff > me['size']):
                    elok = 1
                    # §12.3 3d-d: {gen,slot} handle + resource offset
                    mh = ((me['gen'] & 0xFFFF) << 16) | \
                        be['bind_mem']
                    eb = (boff + off) & 0xFFFFFFFF
                    esz = rng_eff & 0xFFFFFFFF
                    source = ((be['gen'] << 16) | bs, mh, boff, bsz,
                              off, rng_eff, dtype)
        elif self._tex_typ(dtype):
            # §12.3 texel-buffer descriptor — staged pTexelBufferView
            # is a VkBufferView u64 handle (2 words).  The view's
            # size={off,rng}, aux={buffer handle, fmt}; resolve the
            # buffer's bound memory for {mh, eb=bind_off+view_off,
            # esz=view_rng} plus the format id in texdid.
            vw = pay[stg] | (pay[stg + 1] << 32)
            vst, vs, ve = self.resolve(vw, KIND['VkBufferView'])
            if vst == 'OK':
                view_off = ve['size'] & 0xFFFFFFFF
                view_rng = (ve['size'] >> 32) & 0xFFFFFFFF
                texdid = (ve['aux'] >> 32) & 0xFF
                bufhandle = ve['aux'] & 0xFFFFFFFF
                bst, bs, be = self.resolve(bufhandle, KIND['VkBuffer'])
                ext = self._buf_bound_size(be) if bst == 'OK' else None
                if bst == 'OK' and ext is not None and \
                        view_off + view_rng <= ext:
                    ms = be.get('bind_mem', -1)
                    me = self.ent[ms] if 0 <= ms < self.SLOTS else None
                    if (me is not None and
                            me['kind'] == KIND['VkDeviceMemory'] and
                            me['gen'] == be.get('bind_mgen', 0) and
                            (me['aux'] >> 32) & 0xFFFFFFFF != UNBACKED):
                        elok = 1
                        mh = ((me['gen'] & 0xFFFF) << 16) | ms
                        eb = (be.get('bind_off', 0) + view_off) \
                            & 0xFFFFFFFF
                        esz = view_rng & 0xFFFFFFFF
        if self.descriptor_sources is not None and self._img_typ(dtype) and elok:
            source = capture_source(self, KIND, dtype, vw, smp, pay[stg + 4],
                self.apr64(rec_addr + 20) if immutable else None)
            if source is None:
                elok = 0
        # record = {mem{gen,slot}, size, kind, flags, ...[+28]=off}
        self.apw32(out, rec_addr, mh if elok else 0)
        self.apw32(out, rec_addr + 4, esz if elok else 0)
        if self._img_typ(dtype):
            self.apw32(out, rec_addr + 8,
                       (iw[0] & 0xFFFF00FF) | (elok << 8))
            self.apw32(out, rec_addr + 12, iw[1])
            self.apw32(out, rec_addr + 16, iw[2])
            if not immutable:
                self.apw32(out, rec_addr + 20, iw[3])
                self.apw32(out, rec_addr + 24, iw[4])
            self.apw32(out, rec_addr + 28, eb if elok else 0)
        else:
            self.apw32(out, rec_addr + 8, (elok << 8) | dtype)
            if self._tex_typ(dtype):
                # texel-buffer record carries the device format id in
                # the word image descriptors leave to sampler/meta
                self.apw32(out, rec_addr + 12, texdid if elok else 0)
            self.apw32(out, rec_addr + 28, eb if elok else 0)
        if self.descriptor_sources is not None and source is not None:
            self.descriptor_sources[rec_addr] = source
        # DI-L2 per-record validity: an element-resolve failure leaves the
        # all-zero invalid record above (flags bit0 = elok = 0) which the
        # LSU treats as robust-zero / dropped-store on access.  It must
        # NOT poison the set — update-after-bind, partially-bound and
        # nullDescriptor all require an unused invalid element to leave
        # the rest of the set usable.  Set poison is reserved for the
        # structural faults the caller raises directly (missing/
        # incompatible binding row, array-element overrun, spill type
        # mismatch, bad copy), never for a per-element resolve failure.
        return 0

    def _xfer_extent(self, h, kind):
        """§12.3 C/5a: mirror cmdexec's StXf* operand assembly —
        buffer handle -> bound extent (aperture byte base =
        mem.aux[63:32] + bind_offset, xsize = min(buf.size,
        mem.size - bind_off)); None -> DEVICE_LOST."""
        st, _s, be = self.resolve(h, kind)
        if st != 'OK' or be['size'] > 0xFFFFFFFF:
            # dead/unbound/over-4 GiB operand (StXfBufCpl)
            return None
        ms = be.get('bind_mem', -1)
        if ms < 0 or ms >= self.SLOTS or self.ent[ms] is None:
            return None
        me = self.ent[ms]
        bo = be.get('bind_off', 0)
        if (me['kind'] != KIND['VkDeviceMemory'] or
                me['gen'] != be.get('bind_mgen', 0) or
                me['size'] > 0xFFFFFFFF or bo > me['size'] or
                (me['aux'] >> 32) & 0xFFFFFFFF == UNBACKED):
            # §12.3 C: unbacked type-1 memory -> no extent -> LOST;
            # §12.3 3d-d: a recycled bound slot is the same refusal
            return None
        return (((me['aux'] >> 32) & 0xFFFFFFFF) + bo,
                min(be['size'], me['size'] - bo))

    def _xfer_img_extent(self, h, kind):
        """§12.3 C/5b: mirror cmdexec's StXf* image-operand assembly —
        like _xfer_extent plus the layout fields vnfront packed into
        aux={usage,layers,mips,fmt,h,w} / state=layer_bytes>>6."""
        st, _s, ie = self.resolve(h, kind)
        if st != 'OK' or ie['kind'] != KIND['VkImage'] or \
                ie['size'] > 0xFFFFFFFF:
            return None
        ms = ie.get('bind_mem', -1)
        if ms < 0 or ms >= self.SLOTS or self.ent[ms] is None:
            return None
        me = self.ent[ms]
        bo = ie.get('bind_off', 0)
        if (me['kind'] != KIND['VkDeviceMemory'] or
                me['gen'] != ie.get('bind_mgen', 0) or
                me['size'] > 0xFFFFFFFF or bo > me['size'] or
                (me['aux'] >> 32) & 0xFFFFFFFF == UNBACKED):
            return None
        return {'base': ((me['aux'] >> 32) & 0xFFFFFFFF) + bo,
                'size': min(ie['size'], me['size'] - bo),
                'w': ie['aux'] & 0xFFFF,
                'h': (ie['aux'] >> 16) & 0xFFFF,
                'fmt': (ie['aux'] >> 32) & 0xFF,
                'mips': (ie['aux'] >> 40) & 0x1F,
                'layers': (((ie['state'] >> 21) & 7) << 9) |
                          ((ie['aux'] >> 45) & 0x1FF),
                'itype': (ie['state'] >> 19) & 3,
                'layb': (ie['state'] & 0x7FFFF) << 6,
                # MSAA: state[25:24] = log2(samples); the per-array-layer
                # stride is layb<<smp (vnfront imw_lstride_w).  Pixel-data
                # paths still model one sample — see AGENTS-todo MSAA.
                'smp': (ie['state'] >> 24) & 3}

    def _buf_bound_size(self, be):
        """vkCreateBufferView extent: min(buf.size, mem.size - bind_off)
        with NO UNBACKED gate — a lazy type-1 memory is still bound;
        backing is a fetch-time concern.  None -> unbound/dead."""
        ms = be.get('bind_mem', -1)
        if ms < 0 or ms >= self.SLOTS or self.ent[ms] is None:
            return None
        me = self.ent[ms]
        bo = be.get('bind_off', 0)
        if (me['kind'] != KIND['VkDeviceMemory'] or
                me['gen'] != be.get('bind_mgen', 0) or
                me['size'] > 0xFFFFFFFF or bo > me['size']):
            return None
        return min(be['size'], me['size'] - bo)

    def _xfer_record_lost(self, session, r, aux):
        """mirror g6lc_apu_xfer's validation: bounds checked before
        any write; aperture-space src∩dst overlap refused; FILL/UPDATE
        alignment rules.  True -> DEVICE_LOST."""
        T = session['T']
        ct = r['ctype']
        # §5a G3b-iii: the payload is PayMem at absolute addr imm[7]
        ar = self.pay
        abase = r['imm'][7] & 0xFFFFFFFF

        def a64(i):
            return (ar.get(abase + i, 0) |
                    (ar.get(abase + i + 1, 0) << 32))
        if ct in (T['vkCmdCopyBuffer'], T.get('vkCmdCopyBuffer2', -1)):
            se = self._xfer_extent(r['handle'][0], r['kind'][0])
            de = self._xfer_extent(r['handle'][1], r['kind'][1])
            if se is None or de is None:
                return True
            nr = r['imm'][0] & 0xFFFF
            srcs, dsts = [], []
            for i in range(nr):
                so, do, sz = a64(6 * i), a64(6 * i + 2), a64(6 * i + 4)
                if (so > se[1] or sz > se[1] - so or
                        do > de[1] or sz > de[1] - do):
                    return True
                srcs.append((se[0] + so, sz))
                dsts.append((de[0] + do, sz))
            for sb, ssz in srcs:
                for db, dsz in dsts:
                    if (ssz and dsz and
                            sb < db + dsz and db < sb + ssz):
                        return True
            return False
        # ---- §12.3 C/5b: image-class records (XImgChk mirror) --------
        def a32(i):
            return ar.get(abase + i, 0)
        if ct in (T['vkCmdCopyBufferToImage'],
                  T.get('vkCmdCopyBufferToImage2', -1),
                  T['vkCmdCopyImageToBuffer'],
                  T.get('vkCmdCopyImageToBuffer2', -1)):
            b2i = ct in (T['vkCmdCopyBufferToImage'],
                         T.get('vkCmdCopyBufferToImage2', -1))
            img = self._xfer_img_extent(
                r['handle'][1 if b2i else 0],
                r['kind'][1 if b2i else 0])
            buf = self._xfer_extent(
                r['handle'][0 if b2i else 1],
                r['kind'][0 if b2i else 1])
            if img is None or buf is None:
                return True
            nr = r['imm'][1] & 0xFFFF
            bpp = img_fmt_tables(self.m)[1][img['fmt']]
            for i in range(nr):
                o = 14 * i
                bo, rl0, ih0 = a64(o), a32(o + 2), a32(o + 3)
                asp, mip, bl, lc = (a32(o + 4), a32(o + 5),
                                    a32(o + 6), a32(o + 7))
                ox, oy, oz = a32(o + 8), a32(o + 9), a32(o + 10)
                ew, eh, ed = a32(o + 11), a32(o + 12), a32(o + 13)
                wm = img_mdim(img['w'], mip)
                hm = img_mdim(img['h'], mip)
                rl = ew if rl0 == 0 else rl0
                ih = eh if ih0 == 0 else ih0
                if img.get('itype', 1) == 2:
                    if bl != 0 or lc != 1 or ed < 1 or oz + ed > img['layers']:
                        return True
                    bl, lc = oz, ed
                elif oz != 0 or ed != 1 or lc < 1 or bl + lc > img['layers']:
                    return True
                need = (bo + (((lc - 1) * ih + (eh - 1)) * rl + ew)
                        * bpp) if lc >= 1 else 0
                if not (asp in (1, 2) and mip < img['mips'] and
                        ew >= 1 and eh >= 1 and
                        ox + ew <= wm and oy + eh <= hm and
                        rl >= ew and ih >= eh and need <= buf[1]):
                    return True
            return False
        if ct in (T.get('vkCmdBlitImage', -1),
                  T.get('vkCmdBlitImage2', -1)):
            # T1 mirror of xfer XBlitCvt: one unscaled, unflipped region of
            # equal formats runs as CopyImage; anything else is refused
            s0 = self._xfer_img_extent(r['handle'][0], r['kind'][0])
            d0 = self._xfer_img_extent(r['handle'][1], r['kind'][1])
            if s0 is None or d0 is None or (r['imm'][2] & 0xFFFF) != 1:
                return True
            if s0.get('fmt') != d0.get('fmt'):
                return True
            sv = [a32(k) for k in range(20)]

            def sx(v):
                return v - (1 << 32) if v & 0x8000_0000 else v
            ext = [sx(sv[7 + k]) - sx(sv[4 + k]) for k in range(3)]
            dex = [sx(sv[17 + k]) - sx(sv[14 + k]) for k in range(3)]
            return any(e <= 0 for e in ext) or ext != dex
        if ct in (T['vkCmdCopyImage'], T.get('vkCmdCopyImage2', -1)):
            s0 = self._xfer_img_extent(r['handle'][0], r['kind'][0])
            d0 = self._xfer_img_extent(r['handle'][1], r['kind'][1])
            if s0 is None or d0 is None:
                return True
            nr = r['imm'][2] & 0xFFFF
            for i in range(nr):
                o = 17 * i
                asp, sm, sbl, slc = (a32(o), a32(o + 1),
                                     a32(o + 2), a32(o + 3))
                sox, soy, soz = a32(o + 4), a32(o + 5), a32(o + 6)
                das, dm, dbl, dlc = (a32(o + 7), a32(o + 8),
                                     a32(o + 9), a32(o + 10))
                dox, doy, doz = (a32(o + 11), a32(o + 12),
                                 a32(o + 13))
                ew, eh, ed = a32(o + 14), a32(o + 15), a32(o + 16)
                if s0.get('itype', 1) != d0.get('itype', 1):
                    return True
                if s0.get('itype', 1) == 2:
                    if (sbl != 0 or slc != 1 or dbl != 0 or dlc != 1 or
                            ed < 1 or soz + ed > s0['layers'] or
                            doz + ed > d0['layers']):
                        return True
                    sbl, slc, dbl, dlc = soz, ed, doz, ed
                elif (soz != 0 or doz != 0 or ed != 1 or
                      slc < 1 or slc != dlc or
                      sbl + slc > s0['layers'] or
                      dbl + dlc > d0['layers']):
                    return True
                if not (asp == 1 and das == 1 and
                        sm < s0['mips'] and dm < d0['mips'] and
                        ew >= 1 and eh >= 1 and
                        sox + ew <= img_mdim(s0['w'], sm) and
                        soy + eh <= img_mdim(s0['h'], sm) and
                        dox + ew <= img_mdim(d0['w'], dm) and
                        doy + eh <= img_mdim(d0['h'], dm)):
                    return True
            return False
        if ct == T['vkCmdClearColorImage']:
            img = self._xfer_img_extent(r['handle'][0], r['kind'][0])
            if img is None:
                return True
            # §12.3 depth clear: the engine's flag/format consistency
            # check refuses CLEARI on a depth format in either variant
            if img['fmt'] in (12, 13, 14):
                return True
            nr = r['imm'][1] & 0xFFFF
            for i in range(nr):
                o = 4 + 5 * i
                if img.get('itype', 1) == 2:
                    if not (a32(o) == 1 and a32(o + 2) >= 1 and
                            a32(o + 1) + a32(o + 2) <= img['mips'] and
                            a32(o + 3) == 0 and a32(o + 4) == 1):
                        return True
                elif not (a32(o) == 1 and a32(o + 2) >= 1 and
                          a32(o + 1) + a32(o + 2) <= img['mips'] and
                          a32(o + 4) >= 1 and
                          a32(o + 3) + a32(o + 4) <= img['layers']):
                    return True
            return False
        if ct == T['vkCmdClearDepthStencilImage']:
            img = self._xfer_img_extent(r['handle'][0], r['kind'][0])
            if img is None:
                return True
            # stage A: D32_SFLOAT/D16_UNORM only, DEPTH aspect ranges,
            # rangeCount in imm[3], ranges at payload offset 5*i (no
            # colour words)
            if img['fmt'] not in (12, 13):
                return True
            nr = r['imm'][3] & 0xFFFF
            for i in range(nr):
                o = 5 * i
                if img.get('itype', 1) == 2:
                    if not (a32(o) == 2 and a32(o + 2) >= 1 and
                            a32(o + 1) + a32(o + 2) <= img['mips'] and
                            a32(o + 3) == 0 and a32(o + 4) == 1):
                        return True
                elif not (a32(o) == 2 and a32(o + 2) >= 1 and
                          a32(o + 1) + a32(o + 2) <= img['mips'] and
                          a32(o + 4) >= 1 and
                          a32(o + 3) + a32(o + 4) <= img['layers']):
                    return True
            return False
        de = self._xfer_extent(r['handle'][0], r['kind'][0])
        if de is None:
            return True
        doff, dsz = a64(0), a64(2)
        WHOLE = 0xFFFFFFFFFFFFFFFF
        eff = dsz
        if ct == T['vkCmdFillBuffer'] and dsz == WHOLE:
            # rounded down to a multiple of 4 (nearest smaller multiple)
            eff = 0 if doff >= de[1] else (de[1] - doff) & ~3
        if doff & 3:
            return True
        if ct == T['vkCmdUpdateBuffer'] and \
                (dsz & 3 or dsz == 0 or dsz > 65536):
            return True
        if ct == T['vkCmdFillBuffer'] and dsz != WHOLE and dsz & 3:
            return True
        if doff > de[1] or eff > de[1] - doff:
            return True
        return False

    def _qry_op_apply(self, session, r):
        """§12.4 query-op mirror of cmdexec's StQry* ObjPay commit.
        Resolves the queryPool record handle and stamps e['qslots']
        so a later vkGetQueryPoolResults reads the same availability/
        counter the engine wrote.  Returns True -> DEVICE_LOST (the
        op is out of contract for the bounded profile)."""
        T = session['T']
        ct = r['ctype']
        # the queryPool is the VkQueryPool-kind record handle
        ph = 0
        for i in range(4):
            if r['kind'][i] == KIND['VkQueryPool']:
                ph = r['handle'][i]
                break
        if not ph:
            return True
        st, _ps, pe = self.resolve(ph, KIND['VkQueryPool'])
        if st != 'OK' or pe is None or 'qslots' not in pe:
            return True
        ptype = pe['aux'] & 0xFF
        size = pe.get('size') or 0
        slots = pe['qslots']
        qopen = pe.setdefault('qopen', set())
        # committed slot shape mirrors _query_results: statistics pools
        # carry one u64 per enabled counter, other types one scalar.
        # Timestamp slots commit QRY_TS_WILD — cmdexec stamps the real
        # free-running ts_cnt_q cycle count, which no stream model can
        # predict; the .exp reply marks those words wild (flags bit5)
        # instead of comparing a fabricated constant.
        if ptype == 1:
            smask = (pe['aux'] & 0xFFFFFFFF) >> 8
            commit = [0] * sum(1 for b in range(11) if (smask >> b) & 1)
        elif ptype == 2:
            commit = QRY_TS_WILD
        else:
            commit = 0
        if ct == T.get('vkCmdResetQueryPool', -1):
            # cmdrec packs firstQuery->imm[0], queryCount->imm[1]
            # (flags ride rec['flags'], not imm)
            first = r['imm'][0] & 0xFFFFFFFF
            cnt = r['imm'][1] & 0xFFFFFFFF
            if first + cnt > size:
                return True
            for i in range(first, first + cnt):
                slots[i] = None
                qopen.discard(i)
            return False
        if ct == T.get('vkCmdWriteTimestamp', -1):
            qi = r['imm'][1] & 0xFFFFFFFF
            # WRITE_TIMESTAMP is a timestamp-pool op only; the slot
            # commits the wild ts marker (avail + wild u64 counter)
            if ptype != 2 or qi >= size:
                return True
            slots[qi] = commit
            return False
        if ct in (T.get('vkCmdBeginQuery', -1), T.get('vkCmdEndQuery', -1)):
            qi = r['imm'][0] & 0xFFFFFFFF
            fl = r['imm'][1] & 0xFFFFFFFF
            if qi >= size:
                return True
            if ptype == 2:
                # timestamp pool: begin/end degenerate to a stamp —
                # avail + wild ts marker; flags/imm[1] must be 0
                if fl != 0:
                    return True
                slots[qi] = commit
                return False
            # occlusion/statistics: open-table then commit.  The
            # bounded profile tracks no raster contribution, so the
            # committed count is 0 (avail + counter words of 0).
            # cmdexec pins Begin flags<=1 and End imm[1]==0.
            if ct == T.get('vkCmdBeginQuery', -1):
                if fl > 1 or qi in qopen:
                    return True
                qopen.add(qi)
                return False
            if fl != 0 or qi not in qopen:
                return True
            qopen.discard(qi)
            slots[qi] = commit
            return False
        return False   # indexed/2/copy variants: not model-tracked yet

    def _count_draws(self, r):
        """Count-variant indirect draw count: the u32 at countBuffer
        [countBufferOffset] (imm[4:5]) clamped to maxDrawCount (imm[0]).
        Returns the effective draw count, or None when the count
        operand cannot be resolved — a dead handle, unbacked extent, or
        an offset whose 4 bytes fall outside the bound buffer — which
        cmdexec treats as DEVICE_LOST like any other bad operand."""
        be = self._xfer_extent(r['handle'][1], r['kind'][1])
        if be is None:
            return None
        coff = (r['imm'][4] & 0xFFFFFFFF) | \
            ((r['imm'][5] & 0xFFFFFFFF) << 32)
        if coff % 4 or coff + 4 > be[1]:
            return None
        count = self.apr64(be[0] + coff) & 0xFFFFFFFF
        return min(count, r['imm'][0] & 0xFFFFFFFF)

    def _disp_assembly_lost(self, session, s, resume=None):
        """§7b/5a-ii + §12.3 F5: replay one command buffer's records
        the way cmdexec does at submit; True -> DEVICE_LOST on the
        fence.  Descriptor state resolves: bound set -> pipeline
        layout's declared set layout {gen,slot} (compatibility), set
        poison bit, pool generation + reset epoch.

        §5a G3b-iii: the record stream is the descriptor's chunk chain
        (self.cbd[slot]); vkCmdExecuteCommands splices each listed
        secondary's records inline through the one-deep stack — a
        nested ExecuteCommands or a dead secondary handle loses the
        submission, and dynamic state deliberately carries across the
        pop (no restore).

        A CmdWaitEvents whose events are not all set returns
        [need, state] instead of a bool: the submission STALLS at that
        record (mirroring cmdexec's poll) until a host vkSetEvent
        lands — _ev_kick resumes the replay at the same record by
        passing the state dict back in as `resume`."""
        T = session['T']
        if resume is not None:
            bound = resume['bound']
            dset = resume['dset']
            vbs = resume['vbs']
            ib = resume['ib']
            ca_ok = resume['ca_ok']
            sp_act = resume['sp_act']
            sp_n = resume['sp_n']
            rp_on = resume['rp_on']
            wk = resume['wk']
            seq = resume['seq']
            ri0 = resume['ri']
        else:
            bound = 0
            dset = [0] * 4
            # G1c: draw-state mirror — vertex-buffer handles, index
            # buffer, active color attachment
            vbs = [0] * 16
            ib = 0
            ca_ok = False
            # bounded multi-subpass mirror of cmdexec's snap_q: the
            # active subpass index, the pass's subpassCount, and the
            # in-pass flag vkCmdNextSubpass validates against
            sp_act = 0
            sp_n = 0
            rp_on = False
            # G1c: work-port sequence incl. internal render-pass
            # CLEAR items (BeginRP loadOp CLEAR emits a
            # CLEAR_ATTACHMENTS work before any following record
            # work)
            wk = []
            ri0 = 0
            seq = None
        d = self.cbd.get(s)
        if d is None:
            return True

        def expand(recs, depth):
            """Inline the secondary buffers' records; None -> lost."""
            seq = []
            for r in recs:
                if r['ctype'] == T.get('vkCmdExecuteCommands', -1):
                    if depth:
                        return None        # beyond one-deep stack
                    ab = r['imm'][7] & 0xFFFFFFFF
                    for i in range(r['imm'][0] & 0xFFFF):
                        sh = self.pay.get(ab + i, 0)
                        st2, s2, _e2 = self.resolve(
                            sh, KIND['VkCommandBuffer'])
                        if st2 != 'OK':
                            return None
                        d2 = self.cbd.get(s2)
                        if d2 is None:
                            return None
                        sub = expand(d2['recs'], depth + 1)
                        if sub is None:
                            return None
                        seq += sub
                else:
                    seq.append(r)
            return seq
        if seq is None:
            seq = expand(d['recs'], 0)
            if seq is None:
                return True
        for ri in range(ri0, len(seq)):
            r = seq[ri]
            ct = r['ctype']
            # generic per-record handle resolve (cmdexec StResReq)
            for i in range(4):
                h = r['handle'][i]
                if h:
                    st, _s, _e = self.resolve(h, r['kind'][i])
                    if st != 'OK':
                        return True
            # §multi-draw-indirect Count: the u32 draw count lives in
            # countBuffer at exec; resolve it now so a zero count
            # suppresses the work item exactly like drawCount==0 and the
            # stride expansion below knows N.  An unresolvable count
            # operand loses the submission like any bad operand fetch.
            cnt_ids = (T.get('vkCmdDrawIndirectCount', -1),
                       T.get('vkCmdDrawIndexedIndirectCount', -1))
            cnt_draws = -1
            if ct in cnt_ids:
                cnt_draws = self._count_draws(r)
                if cnt_draws is None:
                    return True
            # §5a G3b-iii: an indirect draw with drawCount==0 fetches
            # nothing and issues no work — no item, no rast scratch
            ind_noop = ct in (T.get('vkCmdDrawIndirect', -1),
                              T.get('vkCmdDrawIndexedIndirect', -1),
                              *cnt_ids) and \
                (cnt_draws == 0 if ct in cnt_ids else r['imm'][0] == 0)
            if self.is_work(ct) and not ind_noop:
                wk.append(ct)
                # G1c: a draw routes to g6lc_apu_rast, which lazily
                # ALLOC_PRIVs its 128 KiB scratch ring on first use and
                # never frees it — the page count must mirror that
                if ct in (T.get('vkCmdDraw', -1),
                          T.get('vkCmdDrawIndexed', -1),
                          T.get('vkCmdDrawIndirect', -1),
                          T.get('vkCmdDrawIndexedIndirect', -1),
                          *cnt_ids,
                          T.get('vkCmdClearAttachments', -1)) and \
                        not self._rast_scr:
                    self._rast_scr = True
                    self.pg_alloc(RAST_SCRATCH_BYTES, priv=True)
            if ct == T['vkCmdBindPipeline']:
                bound = r['handle'][0]
            elif ct in (T['vkCmdBindDescriptorSets'],
                        T.get('vkCmdBindDescriptorSets2', -1)):
                # §12.3 F5 payload stream: {handle,ndyn} pairs then the
                # dynamic-offset words — §5a G3b-iii: absolute PayMem
                abase = r['imm'][7] & 0xFFFFFFFF
                fs = r['imm'][1] & 0xFFFF
                nset = r['imm'][2] & 0xFFFF
                for i in range(max(0, min(nset, 4 - fs))):
                    dset[fs + i] = self.pay.get(abase + 2 * i, 0)
            elif ct in (T.get('vkCmdSetEvent', -1),
                        T.get('vkCmdResetEvent', -1)):
                # §5a G3b-iii: BARRIER class — drains, then writes the
                # event's ObjTab state[0]; a dead event loses the
                # submission like any stale record-time object
                st2, _es, ee = self.resolve(r['handle'][0],
                                            KIND['VkEvent'])
                if st2 != 'OK':
                    return True
                ee['state'] = (ee['state'] & ~1) | \
                    (1 if ct == T.get('vkCmdSetEvent', -2) else 0)
            elif ct == T.get('vkCmdWaitEvents', -1):
                # §5a G3b-iii: drains then polls each listed event's
                # state[0] (64-cycle cadence); a dead handle loses the
                # submission; an unset event STALLS the replay here —
                # the submission stays outstanding (the A1 watchdog
                # bounds a never-set event) until a host vkSetEvent
                # resumes it at this same record
                abase = r['imm'][7] & 0xFFFFFFFF
                need = []
                dead = False
                for i in range(r['imm'][0] & 0xFFFF):
                    eh = self.pay.get(abase + i, 0)
                    st2, es_, ee = self.resolve(eh, KIND['VkEvent'])
                    if st2 != 'OK':
                        dead = True
                        break
                    if not (ee['state'] & 1):
                        need.append((es_, ee['gen']))
                if dead:
                    return True
                if need:
                    self.aux_work[s] = wk
                    return [need, dict(
                        seq=seq, ri=ri, bound=bound,
                        dset=list(dset), vbs=list(vbs), ib=ib,
                        ca_ok=ca_ok, sp_act=sp_act, sp_n=sp_n,
                        rp_on=rp_on, wk=wk)]
            elif ct in (T['vkCmdDispatch'],
                        T.get('vkCmdDispatchBase', -1),
                        T.get('vkCmdDispatchIndirect', -1),
                        T.get('vkCmdDraw', -1),
                        T.get('vkCmdDrawIndexed', -1),
                        T.get('vkCmdDrawIndirect', -1),
                        T.get('vkCmdDrawIndexedIndirect', -1),
                        *cnt_ids):
                if rep_dbg:
                    sys.stderr.write('DISPDBG bound=%x dset=%s plw?\n'
                                     % (bound, ['%x' % d for d in dset]))
                compute = ct in (T['vkCmdDispatch'],
                                 T.get('vkCmdDispatchBase', -1),
                                 T.get('vkCmdDispatchIndirect', -1))
                indirect = ct in (T.get('vkCmdDispatchIndirect', -1),
                                  T.get('vkCmdDrawIndirect', -1),
                                  T.get('vkCmdDrawIndexedIndirect', -1),
                                  *cnt_ids)
                draw = not compute
                # G1c: a draw also wants an active color attachment —
                # either missing loses the submission like the
                # no-pipeline dispatch (§5a G3b-iii: indirect draws
                # take the same guard before the operand fetch).
                if bound == 0 or (draw and not ca_ok):
                    return True
                if ind_noop:
                    continue
                if indirect:
                    # the operand struct reads through the bound
                    # buffer's extent — off + len must fit
                    be = self._xfer_extent(r['handle'][0],
                                           r['kind'][0])
                    if be is None:
                        return True
                    lenb = 20 \
                        if ct in (T.get('vkCmdDrawIndexedIndirect', -2),
                                  T.get('vkCmdDrawIndexedIndirectCount', -2)) \
                        else 16 if draw else 12
                    off = r['imm'][2] & 0xFFFFFFFF
                    # §multi-draw-indirect: a draw-indirect record issues
                    # one work item per stride-stepped command — drawCount
                    # rides imm[0] (non-Count) or the countBuffer u32
                    # clamped to maxDrawCount (Count), stride imm[1].
                    # Every command's byte range must fit the resolved
                    # operand extent, mirroring cmdexec's per-step
                    # StDsDone bounds check; dispatch-indirect keeps the
                    # single-fetch profile.
                    if ct in (T.get('vkCmdDrawIndirect', -1),
                              T.get('vkCmdDrawIndexedIndirect', -1),
                              *cnt_ids):
                        ndraw = cnt_draws if ct in cnt_ids else \
                            (r['imm'][0] & 0xFFFFFFFF)
                        stride = r['imm'][1] & 0xFFFFFFFF
                        # last command's end offset; stride==0 aliases every
                        # command onto the first so only its own range counts
                        last = off + lenb if stride == 0 else \
                            off + (ndraw - 1) * stride + lenb
                        if (off > be[1] or last > be[1] or
                                ndraw > IND_WORK_MAX):
                            return True
                        # primary item was appended above; each further
                        # stride-stepped command issues one more work item
                        wk.extend([ct] * (ndraw - 1))
                    elif off > be[1] or be[1] - off < lenb:
                        return True
                st, _s, pe = self.resolve(bound, KIND['VkPipeline'])
                if st != 'OK':
                    return True
                # G1c: a draw bound to a compute pipeline loses the
                # submission (aux[6] marks a graphics pipeline)
                if draw and not (pe['aux'] >> 6) & 1:
                    return True
                # pipeline-subpass admission (StDsPipeCpl mirror):
                # the pipeline's declared subpass parks in aux[9:8]
                # and must equal the render pass's active subpass
                if draw and sp_act != ((pe['aux'] >> 8) & 3):
                    return True
                pls = (pe['aux'] >> 32) & 0xFFFF
                plg = (pe['aux'] >> 48) & 0xFFFF
                ple = self.ent[pls] if pls < self.SLOTS else None
                if (ple is None or
                        ple['kind'] != KIND['VkPipelineLayout'] or
                        ple['gen'] != plg):
                    return True
                plpay = ((ple['aux'] >> 48) & 0xFFFF) << 6
                plw = (ple['aux'] >> 32) & 0xFFFF
                for dsi in range(4):
                    if rep_dbg:
                        sys.stderr.write(
                            'DISPDBG s=%d dset=%x plw=%d slid?\n'
                            % (dsi, dset[dsi], plw))
                    if dset[dsi] == 0 or plw < 4 + 2 * dsi:
                        continue
                    slid = (self.pay.get(plpay + 2 + 2 * dsi, 0) |
                            self.pay.get(plpay + 3 + 2 * dsi, 0) << 32)
                    lst, lsl, lle = self.resolve(
                        slid, KIND['VkDescriptorSetLayout'])
                    if lst != 'OK':
                        return True
                    slh = ((lle['gen'] << 16) | lsl) & 0xFFFFFFFF
                    sst, _ssl, sse = self.resolve(
                        dset[dsi], KIND['VkDescriptorSet'])
                    if sst != 'OK':
                        return True
                    if (sse['aux'] >> 31) & 1:
                        return True        # poisoned set
                    # §12.3 F5-d: compatibility by content — resolve
                    # the set's DSL {gen,slot} (aux[63:32]) and compare
                    # the FNV-1a row hash in state[31:0], not handles
                    sdsl = (sse['aux'] >> 32) & 0xFFFFFFFF
                    sde = self.ent[sdsl & 0xFFFF] \
                        if (sdsl & 0xFFFF) < self.SLOTS else None
                    if (sde is None or sde['kind'] !=
                            KIND['VkDescriptorSetLayout'] or
                            sde['gen'] != (sdsl >> 16) & 0xFFFF or
                            sde['state'] != lle['state']):
                        return True        # incompatible layout
                    ph = sse['size'] & 0xFFFFFFFF
                    psl = ph & 0xFFFF
                    ppe = self.ent[psl] if psl < self.SLOTS else None
                    if rep_dbg:
                        sys.stderr.write(
                            'DISPDBG pool sst=%s sse_aux=%x ph=%x ppe=%s\n'
                            % (sst, sse['aux'], ph,
                               None if ppe is None else (
                                   ppe['kind'], ppe['gen'],
                                   ppe['state'])))
                    if (ppe is None or
                            ppe['kind'] != KIND['VkDescriptorPool'] or
                            ppe['gen'] != (ph >> 16) & 0xFFFF or
                            (ppe['state'] & 0xFFFF) !=
                            (sse['state'] & 0xFFFF)):
                        return True        # dead pool / stale epoch
                if draw:
                    # G1c draw tail: every valid pipeline binding with
                    # a recorded vertex-buffer handle resolves through
                    # the shared buffer-operand resolver; indexed
                    # draws resolve the index buffer the same way
                    pb = ((pe['aux'] >> 16) & 0xFFFF) << 6
                    for b in range(16):
                        bw = self.pay.get(pb + 1 + b, 0)
                        bnd = (bw >> 16) & 0xF
                        if (bw >> 20) & 1 and vbs[bnd] and \
                                self._xfer_extent(
                                    vbs[bnd], KIND['VkBuffer']) is None:
                            return True
                    if ct == T.get('vkCmdDrawIndexed', -1) and ib and \
                            self._xfer_extent(ib, KIND['VkBuffer']) \
                            is None:
                        return True
            elif ct in (T.get('vkCmdBeginRenderPass', -1),
                        T.get('vkCmdBeginRenderPass2', -1)):
                if os.environ.get('VN_BR_DBG'):
                    print('BR_PAY=%s' % ' '.join(
                        '%d:%08x' % (i, w & 0xFFFFFFFF)
                        for i, w in enumerate(rec['pay'])),
                        file=sys.stderr)
                # G1c/G2a: the StBrp* chain — rp/fb record handles ->
                # rp ObjPay parse (attachment table + subpass refs) ->
                # per-attachment fb view id -> view -> image -> bound
                # memory.  A null handle (record-time miss) or any
                # dead operand loses the submission.
                ca_ok = False
                rp_on = False
                sp_act = 0
                sp_n = 0
                if not r['handle'][0] or not r['handle'][1]:
                    return True
                st, _s, rpe = self.resolve(
                    r['handle'][0], KIND['VkRenderPass'])
                if st != 'OK':
                    return True
                st, _s, fbe = self.resolve(
                    r['handle'][1], KIND['VkFramebuffer'])
                if st != 'OK':
                    return True
                # rp ObjPay: {A, {fmt,loadOp,storeOp}*A, subpassCount,
                # per subpass {C, cref*C, [dref]}} — the keep-fields emit
                # one block per VkSubpassDescription in struct order.
                rp_pay = ((rpe['aux'] >> 48) & 0xFFFF) << 6
                rp_w = (rpe['aux'] >> 32) & 0xFFFF
                na_ = self.pay.get(rp_pay, 0)
                # renderpass attachmentCount: up to 10 slots = 8 colour +
                # depth + stencil (cmdexec att_img_q[9:0] / brp_att_q 1..10)
                if na_ == 0 or na_ > 10:
                    return True
                lds = [self.pay.get(rp_pay + 2 + 3 * k, 0)
                       for k in range(na_)]
                ns = self.pay.get(rp_pay + 1 + 3 * na_, 0)
                if ns == 0 or ns > 4:
                    return True
                pos = rp_pay + 2 + 3 * na_
                crefs, dref = [], 0xFFFFFFFF
                if ns == 1:
                    nc = self.pay.get(pos, 0)
                    # colour attachment refs per subpass: up to 8
                    # (cmdexec sp_cref_q[..][7:0])
                    if nc > 8:
                        return True
                    crefs = [self.pay.get(pos + 1 + j, 0)
                             for j in range(nc)]
                    pos += 1 + nc
                    if rp_w > pos - rp_pay:
                        dref = self.pay.get(pos, 0)
                        pos += 1
                    for cv in crefs:
                        if cv != 0xFFFFFFFF and cv >= na_:
                            return True
                    if dref != 0xFFFFFFFF and dref >= na_:
                        return True
                else:
                    # multi-subpass blocks are {C_i, cref_i*C_i} only —
                    # a depth reference would append an ambiguous word per
                    # subpass, so the bounded profile requires exact
                    # consumption of the payload (depth-free).  Draws
                    # are subpass-0-only until pipeline-subpass
                    # admission lands, so ca_ok keys on the FIRST
                    # block's refs — the same row cmdexec snapshots
                    # into ca_q/da_q for subpass 0
                    for si in range(ns):
                        nc = self.pay.get(pos, 0)
                        if nc > 8:
                            return True
                        refs = [self.pay.get(pos + 1 + j, 0)
                                for j in range(nc)]
                        for cv in refs:
                            if cv != 0xFFFFFFFF and cv >= na_:
                                return True
                        if si == 0:
                            crefs = refs
                        pos += 1 + nc
                    if pos - rp_pay != rp_w:
                        return True
                # resolve every attachment's view -> image -> memory
                fb_pay = ((fbe['aux'] >> 48) & 0xFFFF) << 6
                for k in range(na_):
                    vid = (self.pay.get(fb_pay + 3 + 2 * k, 0) |
                           (self.pay.get(fb_pay + 4 + 2 * k, 0) << 32))
                    st, _vs, ve = self.resolve(vid, KIND['VkImageView'])
                    if st != 'OK':
                        return True
                    islot = ve['aux'] & 0xFFFF
                    ie = self.ent[islot] if islot < self.SLOTS else None
                    if (ie is None or ie['kind'] != KIND['VkImage'] or
                            ie['size'] > 0xFFFFFFFF or
                            ie.get('bind_mem', -1) < 0 or
                            ie['bind_mem'] >= self.SLOTS):
                        return True
                    me = self.ent[ie['bind_mem']]
                    if (me is None or
                            me['kind'] != KIND['VkDeviceMemory'] or
                            me['gen'] != ie.get('bind_mgen', 0) or
                            me['size'] > 0xFFFFFFFF or
                            ie.get('bind_off', 0) > me['size'] or
                            (me['aux'] >> 32) & 0xFFFFFFFF == UNBACKED):
                        return True
                ca_ok = any(cv != 0xFFFFFFFF for cv in crefs) or \
                    dref != 0xFFFFFFFF
                rp_on = True
                sp_act = 0
                sp_n = ns
                # per-attachment loadOp CLEAR -> one internal raster
                # clear work item each, in attachment order
                for k in range(na_):
                    if lds[k] == 1:
                        wk.append(
                            session['T'].get('vkCmdClearAttachments',
                                             121))
                if any(ld == 1 for ld in lds) and not self._rast_scr:
                    self._rast_scr = True
                    self.pg_alloc(RAST_SCRATCH_BYTES, priv=True)
            elif ct in (T.get('vkCmdEndRenderPass', -1),
                        T.get('vkCmdEndRenderPass2', -1)):
                rp_on = False      # state only — no operand resolution
            elif ct == T.get('vkCmdNextSubpass', -1):
                # mirror cmdexec's bounded advance: only inside an
                # active pass with a following subpass — the snapshot
                # itself is replay-side state, not assembly work
                if not rp_on or sp_act + 1 >= sp_n:
                    return True
                sp_act += 1
            elif ct in (T.get('vkCmdBindVertexBuffers', -1),
                        T.get('vkCmdBindVertexBuffers2', -1)):
                # G1c: payload = [bindingCount resolved handles]
                # [bindingCount u64 offsets] at imm[7] — §5a G3b-iii:
                # absolute PayMem addresses
                abase = r['imm'][7] & 0xFFFFFFFF
                fbnd = r['imm'][0] & 0xFFFF
                nbind = r['imm'][1] & 0xFFFF
                for i in range(min(nbind, 16 - fbnd)):
                    vbs[fbnd + i] = self.pay.get(abase + i, 0)
            elif ct in (T.get('vkCmdBindIndexBuffer', -1),
                        T.get('vkCmdBindIndexBuffer2', -1)):
                ib = r['handle'][0]
            elif ct in (T['vkCmdCopyBuffer'], T.get('vkCmdCopyBuffer2', -1),
                        T['vkCmdFillBuffer'],
                        T['vkCmdUpdateBuffer'],
                        T['vkCmdCopyBufferToImage'],
                        T.get('vkCmdCopyBufferToImage2', -1),
                        T['vkCmdCopyImageToBuffer'],
                        T.get('vkCmdCopyImageToBuffer2', -1),
                        T['vkCmdCopyImage'],
                        T.get('vkCmdCopyImage2', -1),
                        T.get('vkCmdBlitImage', -1),
                        T.get('vkCmdBlitImage2', -1),
                        T['vkCmdClearColorImage'],
                        T['vkCmdClearDepthStencilImage']):
                # §12.3 C/5a + C/5b: Xfer operand validation runs in
                # the engine — unbound/OOB/overlap/misalignment refuse
                # the record -> DONE_FAULT on the work port.  §7b
                # exception contract: execution-time, not submission-
                # losing — the record's writes are suppressed and the
                # remaining records/buffers continue
                self._xfer_record_lost(session, r, s)
            elif ct in (T.get('vkCmdResetQueryPool', -1),
                        T.get('vkCmdBeginQuery', -1),
                        T.get('vkCmdEndQuery', -1),
                        T.get('vkCmdWriteTimestamp', -1)):
                # query-slot writes ride the same ObjPay commit cmdexec
                # performs — mirror them into e['qslots'] so a later
                # vkGetQueryPoolResults sees populated slots
                if self._qry_op_apply(session, r):
                    return True
        self.aux_work[s] = wk
        return False

    def _ev_kick(self, session):
        """§5a G3b-iii: a host vkSetEvent releases every stalled
        CmdWaitEvents poll whose needed events just became set — the
        resume re-runs the wait record (a still-unset event re-holds
        with refreshed need/state; a dead handle turns the release
        into a lost submission)."""
        for h in self._ev_holds:
            if h['done']:
                continue
            kick = False
            for es, eg in h['need']:
                ee = self.ent[es] if 0 <= es < self.SLOTS else None
                if ee is not None and ee['gen'] == eg and \
                        (ee['state'] & 1):
                    kick = True
                    break
            if not kick:
                continue
            rv = self._disp_assembly_lost(session, h['s'],
                                          resume=h['st'])
            if isinstance(rv, list):
                h['need'], h['st'] = rv
            else:
                h['done'] = True
                h['lost'] = rv

    def reset_ctx(self, ctx=0):
        """-> (retired, pinned remaining).  Walks the ctx list
        newest->oldest like the RTL RESET_CTX arm; each retired slot
        lands on the free stack in that order."""
        ret = pin = 0
        pk = tuple(KIND[k] for k in PAY_KINDS)
        for s in list(self.ctxorder.get(ctx, []))[::-1]:
            e = self.ent[s]
            if e is None or e['ctx'] != ctx:
                continue
            if e['pins'] and not e.get('zomb'):
                pin += 1
                continue
            # G3b-ii: a zombie (pinned RETIRE_LAZY'd module) sweeps
            # like any entry — its pinning pipelines die in the same
            # walk — and its resources release below
            # §7b/5a-ii: release aux-held resources the same way the
            # RETIRE arm does
            if e['kind'] == KIND['VkShaderModule']:
                # parked pCode extent + code shadow
                self.pay_free(((e['aux'] >> 48) & 0xFFFF) << 6,
                              (e['aux'] >> 32) & 0xFFFF)
                self.sh_code.pop((e['gen'] << 16) | s, None)
            elif e['kind'] == KIND['VkPipeline']:
                # module handles ride the ObjPay block tail — UNPIN
                # them; a ZDONE means a zombie module just retired
                pblk = ((e['aux'] >> 16) & 0xFFFF) << 6
                gfx = (e['aux'] >> 6) & 1
                for mh in ([self.pay.get(pblk + 44, 0),
                            self.pay.get(pblk + 46, 0)] if gfx
                           else [self.pay.get(pblk, 0)]):
                    st2, ze = self.unpin(mh)
                    if st2 == 'ZDONE':
                        self.pay_free(((ze['aux'] >> 48) & 0xFFFF) << 6,
                                      (ze['aux'] >> 32) & 0xFFFF)
                        self.sh_code.pop(mh, None)
                self.pay_free(pblk, GP_PAY_WORDS if gfx else 2)
                self.pipe_spec.pop((e['gen'] << 16) | s, None)
            elif e['kind'] == KIND['VkDeviceMemory']:
                # §12.3 C: an unbacked extent frees nothing
                if (e['aux'] >> 32) & 0xFFFFFFFF != UNBACKED:
                    self.pg_free((e['aux'] >> 32) & 0xFFFFFFFF,
                                 e['size'])
            elif e['kind'] == KIND['VkDescriptorPool']:
                # §12.3 F5: pool record store pages at aux[31:0],
                # size[31:0] bytes — §5a G3b-iii: size[63:32] parks a
                # FREE_DESCRIPTOR_SET pool's free-list block
                self.pg_free(e['aux'] & 0xFFFFFFFF,
                             e['size'] & 0xFFFFFFFF)
                flw = (e['size'] >> 32) & 0xFFFF
                if flw:
                    self.pay_free(((e['size'] >> 48) & 0xFFFF) << 6,
                                  flw)
            elif e['kind'] == KIND['VkCommandBuffer']:
                # §5a G3b-iii: descriptor block + chains + pool unlink
                self._cb_retire(s, e)
            elif e['kind'] == KIND['VkCommandPool']:
                # §5a G3b-iii: buffers retire before the pool in this
                # walk, so the chain is normally empty — a pinned
                # buffer skipped above can leave a node; free whatever
                # is still linked (the dangling entry's own retire
                # finds no shadow and skips the second free)
                c = (e['aux'] >> 32) & 0xFFFFFFFF
                while c:
                    nxt = self.pay.get(c + CBD_PNEXT, 0)
                    d = self.cbd_by_addr.pop(c, None)
                    if d is not None:
                        self._cb_freechains(d)
                        self.cbd.pop(d['slot'], None)
                        self.aux_work.pop(d['slot'], None)
                    self.pay_free(c, CBD_WORDS)
                    c = nxt
            if e['kind'] in pk and (e['aux'] >> 32):
                self.pay_free(((e['aux'] >> 48) & 0xFFFF) << 6,
                              (e['aux'] >> 32) & 0xFFFF)
            self._free_slot(s, e)
            ret += 1
        return ret, pin

    # ---- front step ----------------------------------------------------------
    def _err(self, status):
        return VK_ERR_OOM if status in ('FULL',) else VK_ERR_UNKNOWN

    def _lu_slots(self, rec):
        return [i for i in range(8)
                if rec['qv'] >> i & 1 and rec['kind'][i]
                and rec['role'][i] in (0, 3)]

    def step(self, name, ty, words, rec, rep_sim, session):
        """-> dict(result, rep, record, work, fault).  `session` carries
        the CS layout (words list) for RBLOB echo."""
        info = self.m.cmd_info[name]
        act = info['act']
        cls = act['class']
        out = {'result': VK_OK, 'rep': [], 'record': None,
               'apw': [],
               'work': [], 'fault': rec['fault'],
               'payw': [], 'arenaw': [], 'null_mask': set()}
        ewn = self.m.exec_words_count()
        ew = list(self.m.profile_words_pool[:ewn])
        ew += [0] * (ewn - len(ew))
        if rec['fault']:
            out['result'] = VK_ERR_UNKNOWN
            if name == 'vkCreateDevice' and \
                    rec['fault'] == FAULT['FLAGS']:
                # 3d-b: feature bit outside the profile mask is a
                # FEATURE_NOT_PRESENT answer, not a ring fault; the
                # reply still runs (pDevice = NULL)
                out['result'] = VK_ERR_FEATURE
                out['fault'] = 0
                rec2 = dict(rec)
                rec2['fault'] = 0
                self._reply(out, words, rec2, rep_sim, info, ew)
            else:
                self._reply(out, words, rec, rep_sim, info, ew)
            return out
        if len(rec['pay']) > PAY_STAGE:
            # §7b: payload staging overflow is a decode-class fault
            out['result'] = VK_ERR_UNKNOWN
            out['fault'] = APU_VN_FAULT_PAYLOAD
            return out
        if cls == 'UNSUPPORTED':
            out['result'] = VK_ERR_FEATURE
            return out
        # resolve pass (vnfront StResolve/StResCpl)
        hnd = [0] * 8
        lu = []
        for i in self._lu_slots(rec):
            if not rec['q'][i]:
                continue
            st, s, e = self.resolve(rec['q'][i], rec['kind'][i])
            if st != 'OK':
                out['result'] = VK_ERR_UNKNOWN
                self._reply(out, words, rec, rep_sim, info, ew)
                return out
            hnd[i] = (e['gen'] << 16) | s
            lu.append(i)

        def ent_of(i):
            st, _s, e = self.resolve(hnd[i], 0)
            return e

        ct = rec['type']
        obj_kind = act['obj_kind'] or 0

        def blob_ids(slot):
            off, wn = rec['blob'][slot]
            ids = []
            for i in range(wn // 2):
                ids.append(words[off + 2 * i] |
                           (words[off + 2 * i + 1] << 32))
            return ids

        if cls in ('NOP_OK', 'MAP'):
            pass

        elif cls == 'UPDATE':
            # §12.3 F5: vkUpdateDescriptorSets writes 32-byte records
            # through the aperture port.  Staged order: per write
            # {dstSet(2), dstBinding, dstArrayElement, descriptorCount,
            # descriptorType} then descriptorCount buffer infos
            # {buffer(2), offset(2), range(2)} for buffer types
            # (6..9); per copy {srcSet(2), srcBinding, srcArrayElement,
            # dstSet(2), dstBinding, dstArrayElement, descriptorCount}.
            if ct == session['T']['vkUpdateDescriptorSets']:
                stg = 0
                pay = rec['pay']
                for _wi in range(rec['imm'][0] & 0xFFFF):
                    dst = pay[stg] | (pay[stg + 1] << 32)
                    dstb, darr, dcnt, dtype = (pay[stg + 2],
                                               pay[stg + 3],
                                               pay[stg + 4],
                                               pay[stg + 5] & 0xFF)
                    stg += 6
                    st, ds, de = self.resolve(
                        dst, KIND['VkDescriptorSet'])
                    if st != 'OK':
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    dead, le = self.dset_dead(de)
                    sbase = (de['aux'] & 0x1FFFFFF) << 2
                    pois = 0
                    stride = self._upd_stride(dtype)
                    if dead:
                        # pool/layout dead: consume infos, touch nothing
                        stg += (dcnt & 0xFFFF) * stride
                        continue
                    rows = self.lay_rows(le)
                    ridx = next((i for i, r in enumerate(rows)
                                 if r['binding'] == (dstb & 0xFFFF)), None)
                    # §VkWriteDescriptorSet Consecutive Binding Updates:
                    # dstBinding's remaining array elements are filled first;
                    # the remainder spills into subsequent bindings (binding
                    # order, skipping count==0) that share the descriptor
                    # type.  lay_rows decodes type/count/off but not
                    # stageFlags/bindingFlags/immutable-sampler identity, so
                    # the compatibility gate here is type equality only.
                    if ridx is None or rows[ridx]['type'] != dtype:
                        pois = 1
                        stg += (dcnt & 0xFFFF) * stride
                    else:
                        remaining = dcnt & 0xFFFF
                        arr = darr & 0xFFFF
                        cur = ridx
                        while remaining:
                            if cur >= len(rows):
                                pois = 1
                                break
                            row = rows[cur]
                            room = row['count'] - arr
                            if room <= 0:
                                if cur == ridx and row['count'] and arr:
                                    # dstArrayElement beyond dstBinding's
                                    # array — invalid write, not spillover
                                    pois = 1
                                    break
                                cur += 1
                                arr = 0
                                continue
                            if row['type'] != dtype:
                                pois = 1
                                break
                            take = min(remaining, room)
                            for _ in range(take):
                                pois |= self._upd_elem(
                                    out, stg, sbase, row, arr, dtype, pay)
                                stg += stride
                                arr += 1
                            remaining -= take
                            cur += 1
                            arr = 0
                        stg += remaining * stride
                    if pois:
                        de['aux'] |= 0x80000000
                for _ci in range(rec['imm'][1] & 0xFFFF):
                    src = pay[stg] | (pay[stg + 1] << 32)
                    sb, sa = pay[stg + 2], pay[stg + 3]
                    dst = pay[stg + 4] | (pay[stg + 5] << 32)
                    db, da, cn = pay[stg + 6], pay[stg + 7], pay[stg + 8]
                    stg += 9
                    sst, _ss, se = self.resolve(
                        src, KIND['VkDescriptorSet'])
                    sdead, sle = (True, None) if sst != 'OK' \
                        else self.dset_dead(se)
                    srow = None if sle is None else \
                        self.lay_row(sle, sb)
                    dst_, _ds2, dde = self.resolve(
                        dst, KIND['VkDescriptorSet'])
                    ddead, dle = (True, None) if dst_ != 'OK' \
                        else self.dset_dead(dde)
                    drow = None if dle is None else \
                        self.lay_row(dle, db)
                    if ddead:
                        continue      # dst unreachable: touch nothing
                    bad = (sst != 'OK' or sdead or srow is None or
                           drow is None or
                           self.descriptor_sources is not None and srow['type'] != drow['type'] or
                           sa + cn > srow['count'] or
                           da + cn > drow['count'])
                    if bad:
                        dde['aux'] |= 0x80000000
                        continue
                    if drow['immutable'] and drow['type'] == 0:
                        continue
                    so = (se['aux'] & 0x1FFFFFF) << 2
                    do = (dde['aux'] & 0x1FFFFFF) << 2
                    for j in range(cn & 0xFFFF):
                        ra = so + ((srow['off'] + sa + j) << 5)
                        wa = do + ((drow['off'] + da + j) << 5)
                        source = (self.descriptor_sources.get(ra)
                                  if self.descriptor_sources is not None else None)
                        for b in range(4):
                            v = self.apr64(ra + b * 8)
                            if not (drow['immutable'] and b == 3):
                                self.apw32(out, wa + b * 8,
                                           v & 0xFFFFFFFF)
                            if not (drow['immutable'] and b == 2):
                                self.apw32(out, wa + b * 8 + 4,
                                           (v >> 32) & 0xFFFFFFFF)
                        if source is not None:
                            if drow['immutable']:
                                source = immutable_source(source, self.apr64(wa + 20))
                            self.descriptor_sources[wa] = source

        elif cls == 'QUERY':
            ek = self.exec_kind(ct)
            if ek == 'BUFREQ':
                e = ent_of(lu[1] if len(lu) > 1 else lu[0])
                sz = (e['aux'] & 0xFFFFFF00)
                ew[0], ew[1] = sz & 0xFFFFFFFF, (sz >> 32) & 0xFFFFFFFF
                ew[2], ew[3], ew[4] = 256, 0, 3
            elif ek == 'IMGREQ':
                # §12.3 C/5b: size = layers * layer_bytes (aux[53:45]
                # x state[18:0]<<6), alignment 64, both heaps.  MSAA:
                # state[25:24]=log2(samples) scales layer_bytes to the
                # per-array-layer stride samples*plane (mirrors vnfront
                # imw_lstride_w = imw_lay_q << imw_smp_q).
                e = ent_of(lu[1] if len(lu) > 1 else lu[0])
                sz = ((((e['state'] >> 21) & 7) << 9) |
                      ((e['aux'] >> 45) & 0x1FF)) * \
                    (((e['state'] & 0x7FFFF) << 6) <<
                     ((e['state'] >> 24) & 3))
                ew[0], ew[1] = sz & 0xFFFFFFFF, (sz >> 32) & 0xFFFFFFFF
                ew[2], ew[3], ew[4] = 64, 0, 3
            elif ek == 'IMGSUB':
                # §12.3 C/5b: VkSubresourceLayout — walk the mip chain
                # (mirrors StImgMip seeded from the image aux)
                e = ent_of(lu[1] if len(lu) > 1 else lu[0])
                w = e['aux'] & 0xFFFF
                hh = (e['aux'] >> 16) & 0xFFFF
                did = (e['aux'] >> 32) & 0xFF
                mips = (e['aux'] >> 40) & 0x1F
                lays = (((e['state'] >> 21) & 7) << 9) | \
                    ((e['aux'] >> 45) & 0x1FF)
                lay = (e['state'] & 0x7FFFF) << 6
                # MSAA: state[25:24]=log2(samples).  Mirror vnfront
                # StImgSubRep: size = this-mip bytes across all samples
                # (plane<<smp), arrayPitch = per-layer stride
                # (lay<<smp = imw_lstride_w), offset strides by the same.
                # rowPitch and non-3D depthPitch stay per-sample; MSAA is
                # never 3D (img_smp_dimok_w), so the 3D branch is inert.
                smp_ = (e['state'] >> 24) & 3
                lst = lay << smp_
                asp, mip, arr = (rec['imm'][0] & 0xFFFFFFFF,
                                 rec['imm'][1] & 0xFFFFFFFF,
                                 rec['imm'][2] & 0xFFFFFFFF)
                if asp == 1 and mip < mips and arr < lays:
                    acc = off = pit = 0
                    w1 = h1 = 1
                    for mm in range(mips):
                        pt = img_mpitch(self.m, w, did, mm)
                        if mm == mip:
                            off, pit = acc, pt
                            w1, h1 = img_mdim(w, mm), img_mdim(hh, mm)
                        acc += pt * img_mdim(hh, mm)
                    depth_pitch = lst if ((e['state'] >> 19) & 3) == 2 \
                        else pit * h1
                    vals = [arr * lst + off, (pit * h1) << smp_, pit, lst,
                            depth_pitch]
                    for i, v in enumerate(vals):
                        ew[2 * i] = v & 0xFFFFFFFF
                        ew[2 * i + 1] = (v >> 32) & 0xFFFFFFFF
            elif ek == 'ENUMPD':
                ew[0] = 1
                ids = blob_ids(0)
                if rec['imm'][0] and len(ids) >= 1:
                    par = hnd[act['parent_q']] \
                        if act['parent_q'] != 7 else 0
                    st, _h, _s = self.alloc(ids[0],
                                            KIND['VkPhysicalDevice'], par)
                    if st != 'OK':
                        out['result'] = self._err(st)
                    else:
                        self.pd_id = ids[0]
            elif ek == 'ENUMEXT':
                # RU32 count + REXBUF elements from the generated
                # [device_extensions] payload; element count mirrors the
                # client's capacity word (imm[0])
                nx = len(self.m.profile.get('device_extensions', {}))
                payload = self.m.ext_props_payload()
                ew[0] = nx
                ew[1] = nx if rec['imm'][0] else 0
                ew[2:2 + len(payload)] = payload
            elif ek == 'ENUMQF2':
                # family 0 GRAPHICS|COMPUTE|TRANSFER, family 1
                # COMPUTE|TRANSFER on the same ring
                ew[0] = 2
                ew[1] = 2 if rec['imm'][0] else 0
                elt = self.m.qf2_elt()
                ew[2:2 + len(elt)] = elt
            elif ek == 'ENUMQGRP':
                ew[0] = 1
                ew[1] = 1 if rec['imm'][0] else 0
                elt = self.m.pdgrp_elt()
                elt[G.Model.PDID_OFF] = self.pd_id & 0xFFFFFFFF
                elt[G.Model.PDID_OFF + 1] = (self.pd_id >> 32) \
                    & 0xFFFFFFFF
                ew[2:2 + len(elt)] = elt
            elif ek == 'EXTBUF':
                # OPAQUE_FD buffers are export+import capable through
                # the aperture blob; anything else -> zeros
                if (rec['immv'] >> 2) & 1 and rec['imm'][2] == 1:
                    ew[0], ew[1], ew[2] = 3, 1, 1
                else:
                    ew[0] = ew[1] = ew[2] = 0
            elif ek == 'EXTZERO':
                ew[0] = ew[1] = ew[2] = 0
            elif ek == 'SPARSE':
                ew[0] = ew[1] = 0
            elif ek == 'FMT':
                f3 = self.m.fmt3()
                f = rec['imm'][0]
                ew[:3] = f3[3*f:3*f+3] if 0 <= f < 256 else [0, 0, 0]
            elif ek == 'IMGFMT':
                # chained output REXEC bodies consume exec words in
                # reverse chain order (nested reply bodies), then the
                # main VkImageFormatProperties body
                styp = {'VkExternalImageFormatProperties': None,
                        'VkSamplerYcbcrConversionImageFormatProperties':
                        None}
                for n in styp:
                    styp[n] = self.m.stype_values[
                        self.m.reg.type_table[n].s_type]
                wp = 0
                for i in reversed(range(len(rec['chain']))):
                    st = rec['chain'][i][0]
                    if st == styp['VkExternalImageFormatProperties']:
                        ew[wp:wp + 3] = [3, 1, 1]
                        wp += 3
                    elif st == styp[
                            'VkSamplerYcbcrConversionImageFormat'
                            'Properties']:
                        ew[wp] = 0
                        wp += 1
                ip = self.m.imgprops_words()
                ew[wp:wp + len(ip)] = ip
                fu = self.m.fmt_usage(rec['imm'][2])
                f = rec['imm'][0]
                # same checks as ExecImgFmt: supported format, 1D/2D/3D,
                # OPTIMAL/LINEAR, no create flags, usage inside the
                # feature-derived mask
                if not 0 <= f < 256 or not rec['imm'][3] or \
                        rec['imm'][1] > 2 or \
                        rec['imm'][2] > 1 or \
                        rec['imm'][4] != 0 or \
                        (rec['imm'][3] & ~fu[f] & 0xFFFFFFFF) != 0:
                    out['result'] = VK_ERR_FMTNS
            elif ek == 'MRES':
                # vkGetMemoryResourcePropertiesMESA: memoryTypeBits = 3
                ew[0] = 3
            elif ek == 'QRESULTS':
                # vkGetQueryPoolResults (ctype 49): ew[0] = needed byte
                # count, ew[1:] = packed u64 result records for the
                # REXBUF pData reply.
                pe = ent_of(lu[1]) if len(lu) > 1 else None
                # hnd[lu[0]] is the resolved device handle
                # (gen<<16)|slot; its low 16 bits are the device ObjTab
                # slot that pe['parent'] records.
                res, qout = self._query_results(
                    pe, hnd[lu[0]] if lu else 0,
                    rec['imm'][0] & 0xFFFFFFFF,
                    rec['imm'][1] & 0xFFFFFFFF, rec['imm'][2] & 0xFFFFFFFF,
                    rec['q'][2], rec['q'][3])
                out['result'] = res
                # S-TS: a timestamp pool with any published slot in the
                # read range returns wild ts_cnt words — flag the reply
                # so the .exp compare skips the FFFFFFFF pairs instead
                # of demanding a fabricated cycle count
                if pe is not None and (pe['aux'] & 0xFF) == 2:
                    _slots = pe.get('qslots') or []
                    _first = rec['imm'][0] & 0xFFFFFFFF
                    _count = rec['imm'][1] & 0xFFFFFFFF
                    if any(_slots[_first + i] is not None
                           for i in range(_count)
                           if _first + i < len(_slots)):
                        out['rep_wild'] = True
                n = min(len(qout), len(ew))
                ew[:n] = qout[:n]
                ew[n:] = [0] * (len(ew) - n)

        elif cls == 'ALLOC':
            new = next((i for i in range(8)
                        if rec['qv'] >> i & 1 and rec['role'][i] == 1), -1)
            par = hnd[act['parent_q']] if act['parent_q'] != 7 else 0
            if new >= 0:
                # executor fence index -> aux[7:0] (arena-free check
                # happens before the ObjTab alloc, mirroring the front)
                fidx = -1
                if obj_kind == KIND['VkFence']:
                    fidx = next((i for i in range(self.FENCES)
                                 if not self.falloc[i]), -1)
                if obj_kind == KIND['VkFence'] and fidx < 0:
                    out['result'] = VK_ERR_OOM
                elif obj_kind == KIND['VkDescriptorSetLayout']:
                    # §12.3 F5: the layout's ObjPay payload is a row
                    # table — word0 {pad,nbind} then per binding
                    # {binding,type,count} + {off32,dyn,dynbase} built
                    # from the staged {binding,type,count,flags} quads;
                    # >APU_DESC_BND bindings, >16 dynamic elements or
                    # >2047 slice words are device limits -> OOM
                    nbind = rec['imm'][1] & 0xFFFF
                    if nbind > 256:
                        out['result'] = VK_ERR_OOM
                    else:
                        # DI-H2: a VkDescriptorSetLayoutBindingFlagsCreateInfo
                        # pNext MAY prefix pay with {bindingCount,flags[]} —
                        # emitted only while the decoder keep-paths are armed
                        # (a validation-only chain body emits nothing, and the
                        # struct is dual-purpose: update-after-bind AND
                        # variable-count, so chain presence != intent).  The
                        # prefix is self-delimiting: raw pay WITH a prefix
                        # always fails descriptor_bindings (trailing words ->
                        # pos!=len), while the stripped remainder parses.  Only
                        # strip when raw fails and stripped succeeds.  Flags
                        # are array-order (pBindingFlags[i] <-> pBindings[i]),
                        # so binding_seq preserves wire order for the match.
                        lpay = rec['pay']
                        varbind = None
                        if (any(st == 1000161000 for st, _ in
                                rec.get('chain', ()))
                                and descriptor_bindings(lpay, nbind) is None):
                            fcount = lpay[0] if lpay else 0
                            if 0 <= fcount <= 256 and \
                                    1 + fcount < len(lpay):
                                cand = lpay[1 + fcount:]
                                if descriptor_bindings(cand, nbind) is not None:
                                    flags = lpay[1:1 + fcount]
                                    lpay = cand
                                    seq = binding_seq(lpay, nbind)
                                    if seq and flags:
                                        maxb = max(b for b, _ in seq)
                                        for i, (bnum, cnt) in enumerate(seq):
                                            if (bnum == maxb
                                                    and i < len(flags)
                                                    and flags[i] & 0x8):
                                                varbind = {'binding': bnum,
                                                           'max': cnt}
                                                break
                        bindings = descriptor_bindings(lpay, nbind)
                        ns = sum(len(b[4]) for b in bindings) if bindings else 0
                        nw = 1 + 2 * nbind + (nbind + 2 * ns if ns else 0)
                        pbase = self.pay_alloc(nw)
                        if pbase is None:
                            out['result'] = VK_ERR_OOM
                        else:
                            # D-BIND: off seeds at the directory prefix
                            # (ceil(nbind/4) 32B words) so set_bytes covers
                            # directory + records, matching dsl_off_q.
                            off = (nbind + 3) >> 2
                            dn = recs = 0
                            rows = descriptor_rows(lpay, nbind)
                            bad = rows is None
                            for b, ty, cn, _of, dyn, _dnb in rows or []:
                                off += cn
                                recs += cn
                                if dyn:
                                    dn += cn
                                if (varbind is not None
                                        and b == varbind['binding']):
                                    varbind['dyn'] = dyn
                            w = nbind | ((1 << 31) if ns else 0)
                            self.pay[pbase] = w
                            out['payw'].append((pbase, w))
                            if bad:
                                self.pay_free(pbase, nw)
                                out['result'] = VK_ERR_OOM
                            else:
                                imm_next = 1 + 3 * nbind
                                hh = 0x811C9DC5
                                for j, (b, ty, cn, of, dyn, dnb) in enumerate(rows):
                                    samplers = bindings[j][4]
                                    if ns:
                                        a = pbase + 1 + 2 * nbind + j
                                        self.pay[a] = imm_next if samplers else 0
                                        out['payw'].append((a, self.pay[a]))
                                    for sid in samplers:
                                        ss, _slot, se = self.resolve(sid, KIND['VkSampler'])
                                        if ss != 'OK':
                                            bad = True
                                            break
                                        for w in le64(se['aux']):
                                            self.pay[pbase + imm_next] = w
                                            out['payw'].append((pbase + imm_next, w))
                                            imm_next += 1
                                            hh = fnv1a(hh, w)
                                    if bad:
                                        break
                                    for k, w in enumerate(descriptor_row_words(
                                            (b, ty, cn, of, dyn, dnb), bool(samplers))):
                                        a = pbase + 1 + 2 * j + k
                                        w &= 0xFFFFFFFF
                                        self.pay[a] = w
                                        out['payw'].append((a, w))
                                        hh = fnv1a(hh, w)
                                st, h, slot = (('MISS', 0, 0) if bad else self.alloc(
                                    rec['q'][new], obj_kind, par))
                                if st != 'OK':
                                    self.pay_free(pbase, nw)
                                    out['result'] = self._err(st)
                                else:
                                    self.setauxhi(h,
                                                  ((pbase >> 6) << 16) | nw)
                                    self.setaux(h, 0xFFFFFFFF,
                                                (dn << 16) |
                                                ((off << 5) & 0xFFFF))
                                    # §12.3 F5-d: FNV-1a over the
                                    # emitted row words then ndyn ->
                                    # state[31:0]; dispatch compares
                                    # content, not object identity
                                    hh = fnv1a(hh, dn)
                                    self.setstate(h, 0xFFFFFFFF, hh)
                                    # DI-H2: stash the variable-binding
                                    # marker (None when no binding flags
                                    # VARIABLE_DESCRIPTOR_COUNT_BIT) so
                                    # vkAllocateDescriptorSets can size
                                    # each set by its actual count.
                                    self.ent[slot]['varbind'] = varbind
                                    if self.descriptor_sources is not None:
                                        entry = self.ent[slot]
                                        entry['native_rows'] = tuple(
                                            tuple(row.items()) for row in self.lay_rows(entry))
                                        entry['native_signature'] = (
                                            rec['imm'][0], tuple(
                                                (b, ty, cn, stages, tuple(
                                                    self.resolve(sid, KIND['VkSampler'])[2]['aux']
                                                    for sid in samplers))
                                                for b, ty, cn, stages, samplers in bindings))
                                        entry['native_handle'] = h
                elif obj_kind == KIND['VkDescriptorPool']:
                    # §12.3 F5: Σ pPoolSizes.descriptorCount records of
                    # backing through vgpages; aux[31:0]=page base,
                    # aux[63:32]={nsets,bump}=0, state={maxSets,epoch=0}.
                    # §5a G3b-iii: FREE_DESCRIPTOR_SET_BIT (imm[0][0])
                    # also claims a {w0 count + DsFreeMax extents} ObjPay
                    # free-list block parked in size[63:32], w0 = 0
                    dsum = sum(rec['pay'][2 * i + 1] & 0xFFFFFFFF
                               for i in range(rec['imm'][2] & 0xFFFF))
                    # D-BIND: record store = dsum*32 record bytes +
                    # directory allowance (dsum*8 covers nbind<=elements
                    # layouts; maxSets*32 covers 32B rounding slack).
                    cap = min(dsum * 40 + (rec['imm'][1] & 0xFFFF) * 32,
                              0xFFFFFFFF)
                    pg = self.pg_alloc(cap, priv=True)
                    flb = None
                    if pg is not None and (rec['imm'][0] & 1):
                        flb = self.pay_alloc(DS_FREE_MAX + 1)
                        if flb is None:
                            self.pg_free(pg, cap)
                            out['result'] = VK_ERR_OOM
                            pg = None
                    if pg is None:
                        out['result'] = VK_ERR_OOM
                    else:
                        st, h, slot = self.alloc(rec['q'][new],
                                                 obj_kind, par)
                        if st != 'OK':
                            self.pg_free(pg, cap)
                            if flb is not None:
                                self.pay_free(flb, DS_FREE_MAX + 1)
                            out['result'] = self._err(st)
                        else:
                            e = self.ent[slot]
                            e['size'] = cap
                            if flb is not None:
                                e['size'] |= \
                                    (((flb >> 6) & 0xFFFF) << 48) | \
                                    ((DS_FREE_MAX + 1) << 32)
                                self.pay[flb] = 0
                                out['payw'].append((flb, 0))
                            self.setaux(h, 0xFFFFFFFF, pg)
                            self.setauxhi(h, 0)
                            self.setstate(h, 0xFFFFFFFF,
                                          (rec['imm'][1] & 0xFFFF)
                                          << 16)
                elif obj_kind == KIND['VkPipelineLayout']:
                    # §7b: layout objects take an ObjPay extent BEFORE
                    # the ObjTab alloc; FULL -> OOM, object not created
                    pn = 2
                    nw = len(rec['pay']) + pn
                    pbase = self.pay_alloc(nw)
                    if pbase is None:
                        out['result'] = VK_ERR_OOM
                    else:
                        st, h, slot = self.alloc(rec['q'][new], obj_kind,
                                                 par)
                        if st != 'OK':
                            self.pay_free(pbase, nw)
                            out['result'] = self._err(st)
                        else:
                            prep = rec['imm'][1:1 + pn]
                            for i, w in enumerate(prep + list(rec['pay'])):
                                w &= 0xFFFFFFFF
                                self.pay[pbase + i] = w
                                out['payw'].append((pbase + i, w))
                            self.setauxhi(h, ((pbase >> 6) << 16) | nw)
                elif obj_kind == KIND['VkShaderModule']:
                    # G3b-ii: pCode parks in an ObjPay extent (the CS
                    # blob streams in word-per-op-WRITE), the object
                    # takes aux[63:32]={base>>6,words} and a
                    # validating ShaderCore FILL re-runs the commit
                    # scan — a scan fault fails the create after the
                    # entry retires and the extent frees
                    off, wn = rec['blob'][0]
                    pbase = self.pay_alloc(wn)
                    if pbase is None:
                        out['result'] = VK_ERR_OOM
                    else:
                        for i in range(wn):
                            w = words[off + i] & 0xFFFFFFFF
                            self.pay[pbase + i] = w
                            out['payw'].append((pbase + i, w))
                        st, h, slot = self.alloc(rec['q'][new],
                                                 obj_kind, par)
                        if st != 'OK':
                            self.pay_free(pbase, wn)
                            out['result'] = self._err(st)
                        else:
                            self.setauxhi(h,
                                          ((pbase >> 6) << 16) |
                                          (wn & 0xFFFF))
                            self.sh_code[h] = [
                                self.pay[pbase + i]
                                for i in range(wn)]
                            if self.sh_scan_h(h) is None:
                                self.retire(rec['q'][new], obj_kind)
                                self.pay_free(pbase, wn)
                                self.sh_code.pop(h, None)
                                out['result'] = VK_ERR_UNKNOWN
                elif obj_kind == KIND['VkDeviceMemory']:
                    # 3d-b: pNext policy mirrors vnfront — import structs
                    # refused INVALID_EXTERNAL_HANDLE, export with
                    # handleTypes outside OPAQUE_FD refused likewise,
                    # nonzero AllocateFlagsInfo flags refused
                    # FEATURE_NOT_PRESENT; all before any allocation.
                    im = {n: self.m.stype_values[
                        self.m.reg.type_table[n].s_type]
                        for n in ('VkImportMemoryResourceInfoMESA',
                                  'VkImportMemoryFdInfoKHR')}
                    cv = self.m.cval_named
                    ht_slot = cv['VkExportMemoryAllocateInfo.handleTypes']
                    fl_slot = cv['VkMemoryAllocateFlagsInfo.flags']
                    chained = {st for st, _ in rec['chain']}
                    ext_bad = chained & set(im.values())
                    if (rec['immv'] >> ht_slot) & 1 and \
                            rec['imm'][ht_slot] & ~1:
                        ext_bad.add(1)
                    if ext_bad:
                        out['result'] = VK_ERR_EXT_HANDLE
                    elif (rec['immv'] >> fl_slot) & 1 and \
                            rec['imm'][fl_slot] != 0:
                        out['result'] = VK_ERR_FEATURE
                    else:
                        # §12.3 C two-heap model: type 1 (heap 1,
                        # HOST_VISIBLE) is LAZY — no backing until
                        # MAP_BLOB places it in the guest window;
                        # aux[63:32] = UNBACKED sentinel.  Type 0 stays
                        # eager ALLOC_PRIV in the private arena.
                        ds = next((i for i in range(8)
                                   if rec['qv'] >> i & 1
                                   and not rec['kind'][i]), -1)
                        msz = rec['q'][ds] if ds >= 0 else 0
                        mtype = rec['imm'][2] \
                            if (rec['immv'] >> 2) & 1 else 0
                        if mtype == 1:
                            st, h, slot = self.alloc(
                                rec['q'][new], obj_kind, par)
                            if st != 'OK':
                                out['result'] = self._err(st)
                            else:
                                self.ent[h & 0xFFFF]['size'] = msz
                                self.setauxhi(h, UNBACKED)
                        else:
                            # §7b/5a-ii: vgpages ALLOC_PRIV(size) before
                            # the object; aux[63:32] = page base.
                            # Device memory lives in the private arena —
                            # the guest kernel's shm drm_mm can never
                            # collide with it at MAP_BLOB (F9).  FULL ->
                            # OOM, no object
                            pg = self.pg_alloc(msz, priv=True)
                            if pg is None:
                                out['result'] = VK_ERR_OOM
                            else:
                                st, h, slot = self.alloc(
                                    rec['q'][new], obj_kind, par)
                                if st != 'OK':
                                    self.pg_free(pg, msz)
                                    out['result'] = self._err(st)
                                else:
                                    self.ent[h & 0xFFFF]['size'] = msz
                                    self.setauxhi(h, pg)
                elif obj_kind == KIND['VkImage']:
                    # §12.3 C/5b image create — mirrors StImgCk /
                    # StImgMip / StImgAuxH / StImgState.  Validate
                    # BEFORE the alloc; the entry then carries
                    # aux={usage,layers,mips,fmt,h,w}, state=lay>>6,
                    # size=layers*layer_bytes.
                    did = img_fmt_id(self.m, rec['imm'][2])
                    ity = rec['imm'][1]
                    w, hh = rec['imm'][3] & 0xFFFF, rec['imm'][4] & 0xFFFF
                    depth = rec['imm'][5]
                    mips = rec['imm'][6] & 0x1F
                    lays = rec['imm'][7]
                    extmax = max(w, hh, depth & 0xFFFFFFFF)
                    dim_ok = False
                    if ity == 0:
                        dim_ok = (hh == 1 and depth == 1 and
                                  1 <= w <= 4096 and 1 <= lays <= 2048)
                    elif ity == 1:
                        dim_ok = (depth == 1 and
                                  1 <= w <= 4096 and 1 <= hh <= 4096 and
                                  1 <= lays <= 2048)
                    elif ity == 2:
                        dim_ok = (lays == 1 and
                                  1 <= w <= 256 and 1 <= hh <= 256 and
                                  1 <= depth <= 256)
                    nlay = depth if ity == 2 else lays
                    usage = rec['imm'][10]
                    ilay = rec['imm'][13]
                    # MSAA: imm[8] is raw VkSampleCountFlagBits {1,2,4};
                    # smp = log2(count) is what vnfront packs into
                    # state[25:24].  img_smp_ok_w accepts only {1,2,4};
                    # img_smp_dimok_w additionally requires samples>1 =>
                    # mipLevels==1 and non-3D.  lay stays the per-sample
                    # plane (state[18:0]); the per-layer stride is
                    # lay<<smp and MemReq size is layers*lay<<smp.
                    smp = {1: 0, 2: 1, 4: 2}.get(rec['imm'][8], 3)
                    if did == 0xFF:
                        out['result'] = VK_ERR_FMTNS
                    elif (not dim_ok or
                          smp == 3 or
                          (smp != 0 and
                           (rec['imm'][6] != 1 or ity == 2)) or
                          rec['imm'][9] > 1 or
                          not 1 <= mips <= img_mipcap(extmax) or
                          usage == 0 or
                          usage & ~0x3F or
                          # every supported usage type (TS|TD|S|ST|CA|DSA
                          # = 0x3F) must be granted by the format's
                          # feature-derived usage mask — mirrors vnfront's
                          # APU_VN_FMT_USAGE check.  Gating only the
                          # attachment pair (0x30) let depth formats
                          # accept SAMPLED/STORAGE usage they never
                          # advertised (CTS api.image truthfulness).
                          (usage & 0x3F &
                           ~self.m.fmt_usage(rec['imm'][9])[rec['imm'][2]]
                           & 0xFFFFFFFF) != 0 or
                          ilay not in (0, 1, 2, 5, 6, 7, 8)):
                        out['result'] = VK_ERR_FEATURE
                    else:
                        lay = img_layer_bytes(self.m, w, hh, did, mips)
                        st, h, slot = self.alloc(rec['q'][new],
                                                 obj_kind, par)
                        if st != 'OK':
                            out['result'] = self._err(st)
                        else:
                            e = self.ent[slot]
                            e['size'] = (nlay & 0xFFF) * (lay << smp)
                            self.setaux(h, 0xFFFFFFFF,
                                        (hh << 16) | w)
                            # aux[53:45]=layers[8:0]; state[23:21]=layers[11:9]
                            # (§10.1 maxImageArrayLayers 2048).
                            self.setauxhi(h,
                                          ((usage & 0x3FF) << 22)
                                          | ((nlay & 0x1FF) << 13)
                                          | (mips << 8) | did)
                            self.setstate(h, 0x3FFFFFF,
                                          (smp << 24) |
                                          ((ity & 3) << 19) |
                                          ((lay >> 6) & 0x7FFFF) |
                                          (((nlay >> 9) & 0x7) << 21))
                            # §12.3 image layout tracking: the wire
                            # initialLayout (imm[13]) seeds the tracked
                            # layout; explicit barriers validate
                            # oldLayout against this and publish
                            # newLayout (per-image granularity —
                            # subresource layouts are not tracked
                            # separately)
                            e['layout'] = ilay
                elif obj_kind == KIND['VkImageView']:
                    # §12.3 C/5b view create — mirrors StImgVwCk; the
                    # image entry is the second resolve (lu[1]) and is
                    # watched into ent_q.  aux lo = {baseMip, swz a,b,
                    # g,r, img_slot}, hi = {vt-1, layers, baseLayer,
                    # levels}.
                    st, is_, ie = self.resolve(hnd[lu[1]],
                                               KIND['VkImage'])
                    imips = (ie['aux'] >> 40) & 0x1F
                    # image layers[11:0] = {state[23:21], aux[53:45]}.
                    ilays = (((ie['state'] >> 21) & 7) << 9) | \
                        ((ie['aux'] >> 45) & 0x1FF)
                    ity = (ie['state'] >> 19) & 3
                    vdim = img_view_dim(rec['imm'][1])
                    bm, bl = rec['imm'][8], rec['imm'][10]
                    lc = rec['imm'][9]
                    ac = rec['imm'][11]
                    if lc == 0xFFFFFFFF:
                        lc = imips - bm
                    if ac == 0xFFFFFFFF:
                        ac = (1 if ity == 2 else ilays) - bl
                    ifmt = (ie['aux'] >> 32) & 0xFF
                    # G6LC stencil: did 14 (D24S8) is a depth format — its
                    # packed {stencil,depth} plane uses the DEPTH aspect.
                    asp_ok = (rec['imm'][7] == 2) if ifmt in (12, 13, 14) \
                        else (rec['imm'][7] == 1)
                    fmt_ok = img_fmt_id(self.m, rec['imm'][2]) \
                        == ifmt
                    if (vdim == 7 or
                            not img_view_compat(ity, vdim, bl, ac, ilays) or
                            not asp_ok or
                            rec['imm'][3] > 6 or rec['imm'][4] > 6 or
                            rec['imm'][5] > 6 or rec['imm'][6] > 6):
                        out['result'] = VK_ERR_FEATURE
                    elif not fmt_ok or bm >= imips or lc == 0 or \
                            bm + lc > imips or bl >= ilays or \
                            ac == 0 or bl + ac > ilays:
                        out['result'] = VK_ERR_FMTNS
                    else:
                        st, h, slot = self.alloc(rec['q'][new],
                                                 obj_kind, par)
                        if st != 'OK':
                            out['result'] = self._err(st)
                        else:
                            self.setaux(h, 0xFFFFFFFF,
                                        ((bm & 0xF) << 28)
                                        | ((rec['imm'][6] & 7) << 25)
                                        | ((rec['imm'][5] & 7) << 22)
                                        | ((rec['imm'][4] & 7) << 19)
                                        | ((rec['imm'][3] & 7) << 16)
                                        | (is_ & 0xFFFF))
                            nlay = ilays if vdim == 4 else (
                                6 if vdim == 5 else ac)
                            # view aux: layerCount[11:0]={aux[63:62],
                            # aux[55:46]}, baseLayer[10:0]={aux[61],
                            # aux[45:36]} (§10.1 maxImageArrayLayers 2048).
                            self.setauxhi(h,
                                          ((vdim & 7) << 24)
                                          | (((nlay >> 10) & 0x3) << 30)
                                          | ((bl >> 10) & 0x1) << 29
                                          | ((nlay & 0x3FF) << 14)
                                          | ((bl & 0x3FF) << 4)
                                          | (lc & 0xF))
                            if self.descriptor_sources is not None:
                                self.ent[slot]['native_view_image'] = ie['gen'] << 16 | is_
                elif obj_kind == KIND['VkSampler']:
                    # §12.3 C/5b sampler — mirrors StSamCk; the record's
                    # +20..+27 words are parked in aux
                    if (rec['imm'][1] > 1 or rec['imm'][2] > 1 or
                            rec['imm'][3] > 1 or rec['imm'][8] != 0 or
                            rec['imm'][11] > 7 or rec['imm'][14] > 5 or
                            rec['imm'][4] > 3 or rec['imm'][5] > 3 or
                            rec['imm'][6] > 3 or rec['imm'][15] != 0):
                        out['result'] = VK_ERR_FEATURE
                    else:
                        st, h, slot = self.alloc(rec['q'][new],
                                                 obj_kind, par)
                        if st != 'OK':
                            out['result'] = self._err(st)
                        else:
                            bias = ((rec['imm'][7] >> 31) << 8) | \
                                f32_q44(rec['imm'][7] & 0x7FFFFFFF)
                            self.setaux(h, 0xFFFFFFFF,
                                        (((rec['imm'][10] & 1) << 3)
                                         | (rec['imm'][11] & 7)) << 17
                                        | (rec['imm'][14] & 7) << 14
                                        | (rec['imm'][6] & 7) << 11
                                        | (rec['imm'][5] & 7) << 8
                                        | (rec['imm'][4] & 7) << 5
                                        | (rec['imm'][3] & 1) << 4
                                        | (rec['imm'][2] & 3) << 2
                                        | (rec['imm'][1] & 3))
                            self.setauxhi(h,
                                          (bias << 16)
                                          | (f32_q44(rec['imm'][13])
                                             << 8)
                                          | f32_q44(rec['imm'][12]))
                elif obj_kind == KIND['VkBufferView']:
                    # §12.3 texel-buffer view — the buffer is the second
                    # resolve (lu[1]); bound extent = min(buf.size,
                    # mem.size - bind_off) with no UNBACKED gate (lazy
                    # memory is still bound).  size={offset,range},
                    # aux={buffer handle, fmt}; VK_WHOLE_SIZE resolves
                    # against the bound extent at create.
                    st, bs_, be = self.resolve(hnd[lu[1]],
                                               KIND['VkBuffer'])
                    ext = self._buf_bound_size(be) if st == 'OK' else None
                    did = img_fmt_id(self.m, rec['imm'][1])
                    tb = img_fmt_tables(self.m)[1][did] \
                        if did != 0xFF else 0
                    off = rec['q'][2]
                    rng0 = rec['q'][3]
                    rng = ext - off if (rng0 == 0xFFFFFFFFFFFFFFFF and
                                        ext is not None and
                                        off <= ext) else rng0
                    if st != 'OK' or ext is None:
                        out['result'] = VK_ERR_UNKNOWN
                    elif (did == 0xFF or off > ext or rng == 0 or
                          off + rng > ext or
                          (tb and (off % tb or
                                   (rng0 != 0xFFFFFFFFFFFFFFFF and
                                    rng0 % tb)))):
                        out['result'] = VK_ERR_FMTNS
                    else:
                        st2, h, slot = self.alloc(rec['q'][new],
                                                  obj_kind, par)
                        if st2 != 'OK':
                            out['result'] = self._err(st2)
                        else:
                            self.ent[slot]['size'] = off | (rng << 32)
                            self.setaux(h, 0xFFFFFFFF,
                                        hnd[lu[1]] & 0xFFFFFFFF)
                            self.setauxhi(h, did)
                elif obj_kind in (KIND['VkRenderPass'],
                                  KIND['VkFramebuffer']):
                    # G1c: payload objects — the staged keep words copy
                    # verbatim to ObjPay; aux[63:48]=base,
                    # aux[47:32]=words (the is_pay_kind retire frees it)
                    if os.environ.get('VN_RP_DBG') and \
                            obj_kind == KIND['VkRenderPass']:
                        print('RP_PAY=%s' % ' '.join(
                            '%d:%08x' % (i, w & 0xFFFFFFFF)
                            for i, w in enumerate(rec['pay'])),
                            file=sys.stderr)
                    nw = len(rec['pay'])
                    pbase = self.pay_alloc(nw)
                    if pbase is None:
                        out['result'] = VK_ERR_OOM
                    else:
                        st, h, slot = self.alloc(rec['q'][new],
                                                 obj_kind, par)
                        if st != 'OK':
                            self.pay_free(pbase, nw)
                            out['result'] = self._err(st)
                        else:
                            for i, w in enumerate(rec['pay']):
                                w &= 0xFFFFFFFF
                                self.pay[pbase + i] = w
                                out['payw'].append((pbase + i, w))
                            self.setauxhi(h, ((pbase >> 6) << 16) | nw)
                elif obj_kind == KIND['VkQueryPool']:
                    # bounded native profile: OCCLUSION(0),
                    # PIPELINE_STATISTICS(1) and TIMESTAMP(2) pools
                    # only - queryCount rides size[], slot state is
                    # stamped lazily by the ordered query ops;
                    # occlusion counts generated fragments (no
                    # depth/stencil test in the profile, so every
                    # covered sample passes), statistics pools count
                    # only the draw-stage counters the bounded
                    # pipeline produces (mask 0x87: input-assembly
                    # vertices/primitives, vertex/fragment shader
                    # invocations - geometry/tessellation/clipping/
                    # compute bits refuse at create) and unknown
                    # types refuse before the ObjTab alloc
                    qtype = rec['imm'][1] & 0xFFFFFFFF
                    qcount = rec['imm'][2] & 0xFFFFFFFF
                    qstats = rec['imm'][3] & 0xFFFFFFFF
                    stats_ok = (not qstats & ~0x87 if qtype == 1
                                else not qstats)
                    if (rec['imm'][0] or qtype not in (0, 1, 2) or
                            not stats_ok or qcount > 4096):
                        out['result'] = VK_ERR_FEATURE_NOT_PRESENT
                    else:
                        # the result-slot ObjPay extent must be
                        # allocated exactly like RTL's op_words_q =
                        # queryCount<<4 so later ObjPay consumers
                        # (command-buffer record chunks) land on the
                        # same addresses; qslots stays the semantic
                        # mirror GET reads, aux[63:32] carries the
                        # extent {base_chunk,words} while aux[31:0]
                        # keeps type|statisticsMask
                        pbase = self.pay_alloc(qcount << 4)
                        if pbase is None:
                            out['result'] = VK_ERR_OOM
                        else:
                            st, h, slot = self.alloc(rec['q'][new],
                                                     obj_kind, par)
                            if st != 'OK':
                                self.pay_free(pbase, qcount << 4)
                                out['result'] = self._err(st)
                            else:
                                e = self.ent[slot]
                                e['size'] = qcount
                                e['qslots'] = [None] * qcount
                                self.setauxhi(h, ((pbase >> 6) << 16) |
                                              (qcount << 4))
                                st2, _s2 = self.setaux(
                                    h, 0xFFFFFFFF, qtype | (qstats << 8))
                                if st2 != 'OK':
                                    out['result'] = VK_ERR_UNKNOWN
                else:
                    st, h, slot = self.alloc(rec['q'][new], obj_kind, par)
                    if st != 'OK':
                        out['result'] = self._err(st)
                    elif obj_kind == KIND['VkFence']:
                        st2, _ = self.setaux(h, 0xFF, fidx)
                        if st2 != 'OK':
                            out['result'] = VK_ERR_UNKNOWN
                        else:
                            self.falloc[fidx] = 1
                            # the new object reclaims slot fidx: clear
                            # signaled/lost state left by its previous
                            # occupant (mirrors ex_fence_clr at create)
                            self.fence_sig &= ~(1 << fidx)
                            self.fence_lost &= ~(1 << fidx)
                    elif ct == session['T']['vkCreateBuffer']:
                        if self.descriptor_sources is not None:
                            self.ent[slot]['native_usage'] = rec['imm'][1]
                        ds = next((i for i in range(8)
                                   if rec['qv'] >> i & 1
                                   and not rec['kind'][i]), -1)
                        sz = rec['q'][ds] if ds >= 0 else 0
                        blocks = (sz + 255) >> 8
                        self.ent[h & 0xFFFF]['size'] = sz
                        st2, _s2 = self.setaux(h, 0xFFFFFF00,
                                               (blocks & 0xFFFFFF) << 8)
                        if st2 != 'OK':
                            out['result'] = VK_ERR_UNKNOWN
            else:
                slot = (act['flags'] >> 1) & 1
                if obj_kind == KIND['VkDescriptorSet']:
                    # §12.3 F5: staged layout id -> DSL LOOKUP -> pool
                    # READSLOT (epoch/gen + maxSets + capacity) ->
                    # ALLOC -> aperture-resident zeroed records -> pool
                    # bump.  aux = {layout {gen,slot}, {poison=0, ndyn,
                    # set_base}}; size = pool {gen,slot}; state[15:0] =
                    # the pool epoch.  A failed element nulls the rest.
                    ds_err = False
                    # DI-H2: a VkDescriptorSetVariableDescriptorCountAllocateInfo
                    # pNext MAY prefix pay with {descriptorSetCount,counts[]} —
                    # only while the decoder keep-paths are armed (a
                    # validation-only chain body emits nothing).  The prefix
                    # is self-delimiting: stripping 1+vcount must leave
                    # exactly the 2*nset layout-id words.  counts[ei] is set
                    # ei's ACTUAL variable-binding size (ignored when that
                    # layout has none; absent descriptorSetCount==0 -> 0).
                    payskip = 0
                    vcounts = ()
                    if any(st == 1000161003 for st, _ in
                           rec.get('chain', ())):
                        nset = len(blob_ids(slot))
                        vcount = rec['pay'][0] if rec['pay'] else 0
                        if (0 <= vcount and
                                len(rec['pay']) - (1 + vcount) == 2 * nset):
                            vcounts = tuple(rec['pay'][1:1 + vcount])
                            payskip = 1 + vcount
                    for ei, idv in enumerate(blob_ids(slot)):
                        if ds_err:
                            out['null_mask'].add(ei)
                            continue
                        lay = (rec['pay'][payskip + 2 * ei]
                               | (rec['pay'][payskip + 2 * ei + 1] << 32))
                        st, ls, le = self.resolve(
                            lay, KIND['VkDescriptorSetLayout'])
                        if st != 'OK':
                            out['result'] = VK_ERR_UNKNOWN
                            ds_err = True
                            out['null_mask'].add(ei)
                            continue
                        layh = ((le['gen'] << 16) | ls) & 0xFFFFFFFF
                        ndyn = (le['aux'] >> 16) & 0xFFFF
                        sbyt = le['aux'] & 0xFFFF
                        # DI-H2: shrink this set's slice to the variable
                        # binding's ACTUAL count (pDescriptorCounts[ei]);
                        # the layout's stored sbyt/ndyn assume the max.
                        # The variable binding is the highest-numbered
                        # (last) row, so only the tail shrinks.  A count
                        # above the layout max is a VUID-09380 violation —
                        # clamp defensively.  Sets whose layout has no
                        # variable binding ignore pDescriptorCounts[ei].
                        vb = le.get('varbind')
                        vactual = None
                        if vb is not None:
                            vactual = (vcounts[ei] if ei < len(vcounts)
                                       else 0)
                            if vactual > vb['max']:
                                vactual = vb['max']
                            d = vb['max'] - vactual
                            if d:
                                sbyt -= d << 5
                                if vb.get('dyn'):
                                    ndyn -= d
                        ph = hnd[lu[1]]
                        ps_ = ph & 0xFFFF
                        pe = self.ent[ps_] if ps_ < self.SLOTS else None
                        nsets = ((pe['aux'] >> 44) & 0xFFFFF
                                 if pe else 0)
                        bump = ((pe['aux'] >> 32) & 0xFFF if pe else 0)
                        fl_bump = False
                        if (pe is None or
                                pe['kind'] != KIND['VkDescriptorPool']
                                or pe['gen'] != (ph >> 16) & 0xFFFF
                                or nsets >= (pe['state'] >> 16)):
                            out['result'] = VK_ERR_OOPM
                            ds_err = True
                            out['null_mask'].add(ei)
                            continue
                        flen = sbyt >> 5
                        if (pe['size'] >> 32) & 0xFFFFFFFF:
                            # §5a G3b-iii: FREE_DESCRIPTOR_SET pool —
                            # first-fit the free list (w0 = used
                            # slots, w1..DsFreeMax = {off,len} in 32B
                            # units), falling back to bump space
                            flb = ((pe['size'] >> 48) & 0xFFFF) << 6
                            fn = self.pay.get(flb, 0) & 0xFF
                            hit = -1
                            live = False
                            for fi in range(min(fn, DS_FREE_MAX)):
                                ev = self.pay.get(flb + 1 + fi, 0)
                                eo, el = (ev >> 16) & 0xFFFF, \
                                    ev & 0xFFFF
                                if el != 0:
                                    live = True
                                if el != 0 and el >= flen:
                                    self.pay[flb + 1 + fi] = \
                                        ((eo + flen) << 16) | \
                                        (el - flen)
                                    out['payw'].append(
                                        (flb + 1 + fi,
                                         ((eo + flen) << 16) |
                                         (el - flen)))
                                    sbase = (pe['aux'] & 0xFFFFFFFF) \
                                        + (eo << 5)
                                    fl_bump = True
                                    hit = fi
                                    break
                            if hit < 0 and \
                                    bump * 32 + sbyt > \
                                    (pe['size'] & 0xFFFFFFFF):
                                # bump exhausted — fragmented pool
                                # only when live extents remain; with
                                # none the store is simply out
                                out['result'] = VK_ERR_FRAG if live \
                                    else VK_ERR_OOPM
                                ds_err = True
                                out['null_mask'].add(ei)
                                continue
                        elif bump * 32 + sbyt > \
                                (pe['size'] & 0xFFFFFFFF):
                            out['result'] = VK_ERR_OOPM
                            ds_err = True
                            out['null_mask'].add(ei)
                            continue
                        # §12.3 F5-d: sets are ObjTab children of the
                        # pool — vkResetDescriptorPool /
                        # vkDestroyDescriptorPool sweep them with
                        # RETIRE_KIDS
                        st, h, s = self.alloc(idv, obj_kind, ph)
                        if st != 'OK':
                            out['result'] = self._err(st)
                            ds_err = True
                            out['null_mask'].add(ei)
                            continue
                        if not fl_bump:
                            sbase = (pe['aux'] & 0xFFFFFFFF) + \
                                    (bump << 5)
                        se = self.ent[s]
                        se['size'] = ph & 0xFFFFFFFF
                        self.setaux(h, 0xFFFFFFFF,
                                    ((ndyn & 0x3F) << 25) |
                                    ((sbase >> 2) & 0x1FFFFFF))
                        self.setauxhi(h, layh)
                        self.setstate(h, 0xFFFF, pe['state'] & 0xFFFF)
                        if self.descriptor_sources is not None:
                            se['native_layout'] = dict(le)
                        drows = self.lay_rows(le)
                        # DI-H2: the set's directory row reports the
                        # variable binding's ACTUAL count so record-cache
                        # indexing bounds it (past-actual -> robust-zero).
                        if vactual is not None:
                            for drow in drows:
                                if drow['binding'] == vb['binding']:
                                    drow['count'] = vactual
                                    break
                        # D-BIND: the slice head is the memory binding
                        # directory — one packed 64-bit bindrow per
                        # layout row at sbase + j*8, written for every
                        # row (immutable samplers or not).  The zero-fill
                        # expectations must skip those head words: they
                        # hold the directory, not zero.
                        dwords = len(drows) * 2
                        for k in range(dwords, sbyt >> 2):
                            self.apw32(out, sbase + 4 * k, 0)
                        for j, drow in enumerate(drows):
                            d64 = ((drow['binding'] & 0xFFFF) << 41 |
                                   (drow['count'] & 0xFFFF) << 25 |
                                   (drow['off'] & 0xFFF) << 5 |
                                   (drow['dyn'] & 1) << 4 |
                                   (drow['dynbase'] & 0xF))
                            self.apw32(out, sbase + j * 8,
                                       d64 & 0xFFFFFFFF)
                            self.apw32(out, sbase + j * 8 + 4,
                                       (d64 >> 32) & 0xFFFFFFFF)
                        for row in drows:
                            if not row['immutable']:
                                continue
                            for element in range(row['count']):
                                address = sbase + 32 * (row['off'] + element)
                                sample = row['sampler_base'] + 2 * element
                                self.apw32(out, address + 8,
                                           row['type'] | (0x100 if row['type'] == 0 else 0))
                                self.apw32(out, address + 12, 0)
                                self.apw32(out, address + 20, self.pay[sample])
                                self.apw32(out, address + 24, self.pay[sample + 1])
                                if self.descriptor_sources is not None and row['type'] == 0:
                                    self.descriptor_sources[address] = ImageSource(
                                        0, sampler_aux=self.pay[sample] | self.pay[sample + 1] << 32)
                        pe['aux'] = (pe['aux'] & 0xFFFFFFFF) | \
                            ((((nsets + 1) & 0xFFFFF) << 44) |
                             (((bump if fl_bump
                                else bump + (sbyt >> 5)) & 0xFFF)
                              << 32))
                elif obj_kind == KIND['VkPipeline']:
                    if ct == session['T'].get('vkCreateGraphicsPipelines'):
                        # G1c: graphics element — staged keep words in
                        # vk.xml decode order: stageCount, {stage,
                        # module} per stage (VS then FS), pVertexInput
                        # presence, nbind + {binding,stride,inputRate},
                        # nattr + {loc,binding,fmt,offset}, pIA presence
                        # + topology, pRS presence + cullMode +
                        # frontFace, layout id.  Element 0 only; a fail
                        # latches the first error and echoes
                        # VK_NULL_HANDLE like the compute path.
                        gp_err = False
                        for ei, idv in enumerate(blob_ids(slot)):
                            if ei != 0 or gp_err:
                                if not gp_err:
                                    out['result'] = VK_ERR_UNKNOWN
                                gp_err = True
                                out['null_mask'].add(ei)
                                continue
                            gp_err = not self._gpipe_build(
                                idv, rec['pay'], par, out)
                    # G3b-ii: the staged payload is consumed per
                    # element {module id(2), spec presence(1), layout
                    # id(2)}; spec/module/layout miss -> VK_NULL_HANDLE
                    # echo.  The module is LOOKUP'd -> ObjTab PIN'd
                    # for the pipeline's lifetime (no re-scan: the
                    # create-time FILL already validated it), the
                    # layout resolves to a handle, and a 2-word ObjPay
                    # block {module hnd, module parked extent} parks
                    # at aux[31:0]={chunk,16'h0}; aux[63:32]=layout
                    # handle.  (G1c graphics creates ran their element
                    # path above; the compute loop gets an empty list.)
                    gp_ct = session['T'].get('vkCreateGraphicsPipelines')
                    for ei, idv in enumerate(
                            blob_ids(slot) if ct != gp_ct else []):
                        pay = rec['pay']
                        spec = pay[5 * ei + 2] if 5 * ei + 2 < len(pay) \
                            else 1
                        lw = 5 * ei + 3          # layout id lo word
                        spec_entries = None
                        spec_code = None
                        if spec:
                            # COMPUTE-H1 mirror of vnfront StPipeH4/Sp*:
                            # count <= 32; entry {constantID, offset,
                            # size} with size 1/2/4 (8 ->
                            # FEATURE_NOT_PRESENT) and the size_t hi word
                            # 0; then dataSize <= 64, the data blob, and
                            # the layout id.  Element 0 only, like the
                            # RTL's staged cursor.  `offset` is a byte
                            # offset into the blob; specialize() wants
                            # (constantID, value-bytes) so the bytes are
                            # sliced here exactly as read_specialization
                            # does on the native wire form.
                            cur = 5 * ei + 3

                            def w(k):
                                return pay[k] & 0xFFFFFFFF \
                                    if k < len(pay) else 0
                            nmap = w(cur)
                            cur += 1
                            bad = res = None
                            raw_entries = []
                            if ei != 0 or nmap > 32:
                                bad = VK_ERR_UNKNOWN
                            for _m in range(nmap if bad is None else 0):
                                cid, off = w(cur), w(cur + 1)
                                sz, szh = w(cur + 2), w(cur + 3)
                                cur += 4
                                if sz == 8:
                                    bad = VK_ERR_FEATURE_NOT_PRESENT
                                    break
                                if sz not in (1, 2, 4) or szh:
                                    bad = VK_ERR_UNKNOWN
                                    break
                                raw_entries.append((cid, off, sz))
                            if bad is None:
                                ds, dsh = w(cur), w(cur + 1)
                                dcur = cur + 2
                                cur += 2
                                if ds > 64 or dsh:
                                    bad = VK_ERR_UNKNOWN
                                else:
                                    blob = b''.join(
                                        w(dcur + j).to_bytes(4,
                                                             'little')
                                        for j in range(
                                            (ds + 3) // 4))[:ds]
                                    cur += (ds + 3) // 4
                                    spec_entries = []
                                    for cid, off, sz in raw_entries:
                                        if off > ds or sz > ds - off:
                                            bad = VK_ERR_UNKNOWN
                                            break
                                        spec_entries.append(
                                            (cid, blob[off:off + sz]))
                            if bad is not None:
                                out['result'] = bad
                                out['null_mask'].add(ei)
                                continue
                            lw = cur
                        mid = pay[5 * ei] | (pay[5 * ei + 1] << 32)
                        mst, ms, me = self.resolve(
                            mid, KIND['VkShaderModule'])
                        if mst != 'OK':
                            out['result'] = VK_ERR_UNKNOWN
                            out['null_mask'].add(ei)
                            continue
                        mhnd = (me['gen'] << 16) | ms
                        mpark = (me['aux'] >> 32) & 0xFFFFFFFF
                        if self.pin(mhnd) != 'OK':
                            out['result'] = VK_ERR_UNKNOWN
                            out['null_mask'].add(ei)
                            continue
                        if spec_entries is not None:
                            # fold SpecConstant/SpecConstantOp against the
                            # staged overrides — the pipeline's effective
                            # module is the specialized words, kept on
                            # pipe_spec for provenance (compute dispatch is
                            # structural; vn_native_* executes the folded
                            # code).  A profile violation fails create.
                            mcw = self.sh_code.get(mhnd)
                            if mcw is not None:
                                try:
                                    spec_code = specialize(
                                        list(mcw), spec_entries)
                                except (ValueError, IndexError,
                                        KeyError):
                                    self.unpin(mhnd)
                                    out['result'] = VK_ERR_UNKNOWN
                                    out['null_mask'].add(ei)
                                    continue
                        lid = ((pay[lw] if lw < len(pay) else 0) |
                               ((pay[lw + 1] if lw + 1 < len(pay) else 0)
                                << 32))
                        lst, ls, le = self.resolve(
                            lid, KIND['VkPipelineLayout'])
                        pbase = self.pay_alloc(2) if lst == 'OK' \
                            else None
                        st, h, s = ('OK', 0, 0)
                        if pbase is not None:
                            st, h, s = self.alloc(idv, obj_kind, par)
                        if lst != 'OK' or pbase is None or st != 'OK':
                            if pbase is not None:
                                self.pay_free(pbase, 2)
                            self.unpin(mhnd)
                            out['result'] = VK_ERR_UNKNOWN
                            out['null_mask'].add(ei)
                            continue
                        self.pay[pbase] = mhnd
                        self.pay[pbase + 1] = mpark
                        out['payw'].append((pbase, mhnd))
                        out['payw'].append((pbase + 1, mpark))
                        self.setaux(h, 0xFFFF_FFFF,
                                    ((pbase >> 6) & 0xFFFF) << 16)
                        self.setauxhi(h, (le['gen'] << 16) | ls)
                        if spec_code is not None:
                            self.pipe_spec[h] = spec_code
                else:
                    for idv in blob_ids(slot):
                        # §5a G3b-iii: a command buffer is ObjTab entry
                        # + a 64-word ObjPay descriptor block + a link
                        # into the pool's descriptor chain — capacity
                        # is PayMem, not a flop table; parent = pool
                        cpar = hnd[lu[1]] \
                            if obj_kind == KIND['VkCommandBuffer'] \
                            and len(lu) > 1 else par
                        st, h, s = self.alloc(idv, obj_kind, cpar)
                        if st != 'OK':
                            out['result'] = self._err(st)
                            break
                        if obj_kind == KIND['VkCommandBuffer']:
                            cbd = self.pay_alloc(CBD_WORDS)
                            if cbd is None:
                                # PayMem exhausted -> OUT_OF_DEVICE_
                                # MEMORY; the entry retires back out
                                out['result'] = VK_ERR_OOM
                                self.retire(idv, obj_kind)
                                break
                            _st2, ps2, pe = ('OK', -1, None)
                            if len(lu) > 1:
                                _st2, ps2, pe = self.resolve(
                                    hnd[lu[1]], KIND['VkCommandPool'])
                            else:
                                _st2 = 'MISS'
                            if _st2 != 'OK':
                                # dead pool mid-alloc — free the
                                # descriptor, retire the entry
                                self.pay_free(cbd, CBD_WORDS)
                                self.retire(idv, obj_kind)
                                out['result'] = VK_ERR_UNKNOWN
                                break
                            head = ((pe['aux'] >> 32) & 0xFFFFFFFF
                                    if pe is not None else 0)
                            d = {'addr': cbd, 'slot': s,
                                 'flags': (1 << CBF_SECONDARY)
                                          if rec['imm'][0] else 0,
                                 'count': 0, 'rech': 0, 'rect': 0,
                                 'row': 0, 'payh': 0, 'payt': 0,
                                 'ptop': 0, 'pool': hnd[lu[1]],
                                 'own': h, 'pprev': 0, 'pnext': head,
                                 'recs': []}
                            self.cbd[s] = d
                            self.cbd_by_addr[cbd] = d
                            dw = (d['flags'], 0, 0, 0, 0, 0, 0, 0,
                                  d['pool'], d['own'], 0, head)
                            for i, w in enumerate(dw):
                                self.pay[cbd + i] = w & 0xFFFFFFFF
                                out['payw'].append(
                                    (cbd + i, w & 0xFFFFFFFF))
                            if head:
                                self.pay[head + CBD_PPREV] = cbd
                                out['payw'].append(
                                    (head + CBD_PPREV, cbd))
                            if pe is not None:
                                pe['aux'] = (pe['aux'] & 0xFFFFFFFF) | \
                                            (cbd << 32)
                            self.setaux(h, 0xFFFFFFFF, 0)
                            self.setauxhi(h, cbd)

        elif cls == 'RETIRE':
            rt = next((i for i in range(8)
                       if rec['qv'] >> i & 1 and rec['role'][i] == 2), -1)
            ids = ([rec['q'][rt]] if rt >= 0 else blob_ids(0))
            pk = tuple(KIND[k] for k in PAY_KINDS)
            ar = tuple(KIND[k] for k in AUXRET_KINDS)
            for idv in ids:
                aux = 0
                aux_full = 0
                e_sz = 0
                pay_b = pay_w = 0
                if obj_kind in (KIND['VkCommandBuffer'], KIND['VkFence']):
                    st, s, e = self.resolve(idv, obj_kind)
                    if st != 'OK':
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    aux = e['aux'] & 0xFF
                    if obj_kind == KIND['VkCommandBuffer']:
                        # §5a G3b-iii: cmdrec RESET drops the chains,
                        # w10/w11 unlink from the pool chain (the
                        # call-site pool arg heads the unlink), the
                        # descriptor block frees — all before the
                        # entry's RETIRE
                        self._cb_retire(
                            s, e,
                            hnd[lu[1]] if len(lu) > 1 else 0)
                elif obj_kind in ar:
                    # §7b/5a-ii: aux carries the ShaderCore slot
                    # (modules, pipelines) or the aperture page base
                    # (device memory) -- released after the RETIRE
                    st, s, e = self.resolve(idv, obj_kind)
                    if st != 'OK':
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    aux_full = e['aux']
                    e_sz = e['size']
                    if obj_kind == KIND['VkDescriptorPool']:
                        # §12.3 F5-d: RETIRE_KIDS before the pool's own
                        # RETIRE — vkDestroyDescriptorPool with live
                        # sets is legal and must not BUSY_CHILDREN.
                        # The op's operand is the parent SLOT (no
                        # directory probe), not the client id.
                        self.retire_kids(s, KIND['VkDescriptorPool'])
                        # §5a G3b-iii: a FREE_DESCRIPTOR_SET pool parks
                        # its free-list block in size[63:32] — the
                        # retire frees it through the payf path
                        pay_w = (e['size'] >> 32) & 0xFFFF
                        pay_b = ((e['size'] >> 48) & 0xFFFF) << 6
                elif obj_kind == KIND['VkCommandPool']:
                    st, s, e = self.resolve(idv, obj_kind)
                    if st != 'OK':
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    # §5a G3b-iii: DESTROY_POOL walks the descriptor
                    # chain (aux[63:32] head) freeing each buffer's
                    # chains + descriptor block; RETIRE_KIDS then
                    # sweeps the buffer entries so the pool's RETIRE
                    # cannot BUSY_CHILDREN
                    c = (e['aux'] >> 32) & 0xFFFFFFFF
                    while c:
                        nxt = self.pay.get(c + CBD_PNEXT, 0)
                        d = self.cbd_by_addr.pop(c, None)
                        if d is not None:
                            self._cb_freechains(d)
                            self.cbd.pop(d['slot'], None)
                            self.aux_work.pop(d['slot'], None)
                        self.pay_free(c, CBD_WORDS)
                        c = nxt
                    self.retire_kids(s, KIND['VkCommandPool'])
                elif obj_kind == KIND['VkDescriptorSet']:
                    st, s, e = self.resolve(idv, obj_kind)
                    if st != 'OK':
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    # §5a G3b-iii: a FREE_DESCRIPTOR_SET pool takes the
                    # set's record extent back — resolve the minting
                    # pool (set.size[31:0] = pool {gen,slot}) and the
                    # layout (aux[63:32]) for the byte length; any dead
                    # link retires the entry plain, the space stays
                    # claimed
                    ph_ = e['size'] & 0xFFFFFFFF
                    ps_ = ph_ & 0xFFFF
                    pe = self.ent[ps_] if ps_ < self.SLOTS else None
                    layh = (e['aux'] >> 32) & 0xFFFFFFFF
                    ls_ = layh & 0xFFFF
                    le = self.ent[ls_] if ls_ < self.SLOTS else None
                    flen = ((le['aux'] & 0xFFFF) >> 5
                            if (le is not None
                                and le['kind'] ==
                                KIND['VkDescriptorSetLayout']
                                and le['gen'] == (layh >> 16) & 0xFFFF
                                and (le['aux'] & 0xFFFF) != 0) else 0)
                    if (pe is not None
                            and pe['kind'] == KIND['VkDescriptorPool']
                            and pe['gen'] == (ph_ >> 16) & 0xFFFF
                            and (pe['size'] >> 32) & 0xFFFFFFFF
                            and flen):
                        # insert {off,len} with in-place neighbour
                        # absorb; first dead slot wins, else append,
                        # else the extent leaks (list saturated)
                        flb = ((pe['size'] >> 48) & 0xFFFF) << 6
                        foff = (((e['aux'] & 0x1FFFFFF) << 2)
                                - (pe['aux'] & 0xFFFFFFFF)) >> 5
                        fn = self.pay.get(flb, 0) & 0xFF
                        dead = -1
                        for fi in range(min(fn, DS_FREE_MAX)):
                            ev = self.pay.get(flb + 1 + fi, 0)
                            eo, el = (ev >> 16) & 0xFFFF, ev & 0xFFFF
                            if el == 0:
                                if dead < 0:
                                    dead = fi
                            elif eo + el == foff or foff + flen == eo:
                                foff = min(eo, foff)
                                flen += el
                                self.pay[flb + 1 + fi] = 0
                                out['payw'].append((flb + 1 + fi, 0))
                        if dead >= 0:
                            wv = (foff << 16) | flen
                            self.pay[flb + 1 + dead] = wv
                            out['payw'].append((flb + 1 + dead, wv))
                        elif fn < DS_FREE_MAX:
                            wv = (foff << 16) | flen
                            self.pay[flb + 1 + fn] = wv
                            self.pay[flb] = fn + 1
                            out['payw'].append((flb + 1 + fn, wv))
                            out['payw'].append((flb, fn + 1))
                        # nsets-- (bump parked)
                        nh = (pe['aux'] >> 32) & 0xFFFFFFFF
                        nh = (((nh >> 12) - 1) << 12) | (nh & 0xFFF)
                        pe['aux'] = (pe['aux'] & 0xFFFFFFFF) | \
                                    (nh << 32)
                elif obj_kind in pk:
                    # §7b: payload kinds take the same pre-LOOKUP; the
                    # extent in aux[63:32] is freed after the RETIRE
                    st, s, e = self.resolve(idv, obj_kind)
                    if st != 'OK':
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    pay_w = (e['aux'] >> 32) & 0xFFFF
                    pay_b = ((e['aux'] >> 48) & 0xFFFF) << 6
                if obj_kind == KIND['VkShaderModule']:
                    # G3b-ii: RETIRE_LAZY — the id tombstones now; a
                    # pinned module zombifies until its last UNPIN
                    st, s, zomb = self.retire_lazy(idv, obj_kind)
                else:
                    st, s = self.retire(idv, obj_kind)
                    zomb = False
                if st != 'OK':
                    out['result'] = self._err(st)
                    break
                if pay_w:
                    self.pay_free(pay_b, pay_w)
                if obj_kind == KIND['VkFence'] and aux < self.FENCES:
                    self.falloc[aux] = 0
                elif obj_kind == KIND['VkShaderModule']:
                    # an unzombied retire frees the pCode extent and
                    # the code shadow now; a zombie's release rides
                    # the last pipeline UNPIN's ZDONE (or RESET_CTX)
                    if not zomb:
                        self.pay_free(((aux_full >> 48) & 0xFFFF) << 6,
                                      (aux_full >> 32) & 0xFFFF)
                        self.sh_code.pop((e['gen'] << 16) | s, None)
                elif obj_kind == KIND['VkPipeline']:
                    # the ObjPay block at aux[31:16]<<6 carries the
                    # pinned module handles (gfx: w44/w46, compute:
                    # w0); each UNPIN may retire a zombie (ZDONE) —
                    # free its parked pCode extent + code shadow;
                    # then the block itself frees
                    pblk = ((aux_full >> 16) & 0xFFFF) << 6
                    if (aux_full >> 6) & 1:      # graphics pipeline
                        hs = [self.pay.get(pblk + 44, 0),
                              self.pay.get(pblk + 46, 0)]
                        pbw = 48
                    else:
                        hs = [self.pay.get(pblk, 0)]
                        pbw = 2
                    for mh in hs:
                        st2, ze = self.unpin(mh)
                        if st2 == 'ZDONE':
                            self.pay_free(
                                ((ze['aux'] >> 48) & 0xFFFF) << 6,
                                (ze['aux'] >> 32) & 0xFFFF)
                            self.sh_code.pop(mh, None)
                    self.pay_free(pblk, pbw)
                    self.pipe_spec.pop((e['gen'] << 16) | s, None)
                elif obj_kind == KIND['VkDeviceMemory']:
                    # §12.3 C: an unbacked memory frees nothing
                    if (aux_full >> 32) & 0xFFFFFFFF != UNBACKED:
                        self.pg_free((aux_full >> 32) & 0xFFFFFFFF,
                                     e_sz)
                elif obj_kind == KIND['VkDescriptorPool']:
                    # §12.3 F5-d: record store at aux[31,0],
                    # size[31:0] bytes — §5a G3b-iii: size[63:32]
                    # parks the free-list block (freed via payw above)
                    self.pg_free(aux_full & 0xFFFFFFFF,
                                 e_sz & 0xFFFFFFFF)

        elif cls == 'BIND':
            t2 = (session['T'].get('vkBindBufferMemory2'),
                  session['T'].get('vkBindImageMemory2'))
            if ct in t2 and ct is not None:
                # 3d-b: *Memory2 binds carry {resource, memory,
                # memoryOffset} per pBindInfos element in the staged
                # stream (6 words each); imm[0] = bindInfoCount.  The
                # whole command fails on the first bad element.
                rkind = KIND['VkBuffer'] \
                    if ct == session['T']['vkBindBufferMemory2'] \
                    else KIND['VkImage']
                pay = rec['pay']
                for ei in range(rec['imm'][0] & 0xFFFF):
                    res = pay[ei * 6] | (pay[ei * 6 + 1] << 32)
                    mem = pay[ei * 6 + 2] | (pay[ei * 6 + 3] << 32)
                    off = pay[ei * 6 + 4] | (pay[ei * 6 + 5] << 32)
                    st, _s, e = self.resolve(res, rkind)
                    st2, _s2, me = ('OK', 0, None)
                    if st == 'OK':
                        st2, _s2, me = self.resolve(
                            mem, KIND['VkDeviceMemory'])
                    # §7b: memoryOffset + resource size past the
                    # memory's extent is invalid usage -> refused
                    if st != 'OK' or st2 != 'OK' \
                            or off + e['size'] > me['size']:
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    # §12.3 3d-d: a lazy type-1 memory is backed at
                    # first bind — ALLOC_HI top-down in the guest
                    # window; FULL fails the whole Bind*2 call OOM
                    if ((me['aux'] >> 32) & 0xFFFFFFFF) == UNBACKED:
                        nb = self.pg_alloc_hi(me['size'])
                        if nb is None:
                            out['result'] = VK_ERR_OOM
                            break
                        me['aux'] = (nb << 32) | \
                            (me['aux'] & 0xFFFFFFFF) | 1   # DEVBACKED
                    e['bind_mem'] = _s2
                    e['bind_mgen'] = me['gen']
                    e['bind_off'] = off
            else:
                rs, ms = lu[1], lu[2]
                ds = next((i for i in range(8)
                           if rec['qv'] >> i & 1
                           and not rec['kind'][i]), -1)
                st, _s, e = self.resolve(hnd[rs], 0)
                if st != 'OK':
                    out['result'] = VK_ERR_UNKNOWN
                else:
                    st2, _s2, me = self.resolve(hnd[ms], 0)
                    off = rec['q'][ds] if ds >= 0 else 0
                    # §7b: memoryOffset + resource size past the memory's
                    # extent is invalid usage -> refused
                    if st2 != 'OK' or off + e['size'] > me['size']:
                        out['result'] = VK_ERR_UNKNOWN
                    else:
                        # §12.3 3d-d: same bind-time backing as the
                        # Bind*2 path — ALLOC_HI + DEVBACKED publish
                        if ((me['aux'] >> 32) & 0xFFFFFFFF) == UNBACKED:
                            nb = self.pg_alloc_hi(me['size'])
                            if nb is None:
                                out['result'] = VK_ERR_OOM
                            else:
                                me['aux'] = (nb << 32) | \
                                    (me['aux'] & 0xFFFFFFFF) | 1
                        if out['result'] == VK_OK:
                            e['bind_mem'] = _s2
                            e['bind_mgen'] = me['gen']
                            e['bind_off'] = off

        elif cls in ('CB_BEGIN', 'CB_END', 'CB_RESET', 'RECORD'):
            cb_q = act['cb_q']
            e = ent_of(cb_q)
            # §5a G3b-iii: req.cbd = the descriptor block at
            # aux[63:32]; a missing one is cmdrec BAD_BUF
            cs_ = hnd[cb_q] & 0xFFFF
            d = self.cbd.get(cs_)
            if d is None or (e['aux'] >> 32) == 0:
                d = None
            if cls == 'CB_BEGIN':
                # §6.1 implicit reset: BEGIN on an EXECUTABLE buffer
                # rewinds the stream.  A PENDING buffer means its owner
                # submission is still in flight — the RTL waits for the
                # drain, after which cmdexec's restore reads EXECUTABLE,
                # so normalize the mark here (same result either way)
                if e['state'] & CB_PEND:
                    e['state'] = (e['state'] & ~0xF) | CB_EXEC
                if e['state'] & (CB_REC | CB_INV) or d is None:
                    out['result'] = VK_ERR_UNKNOWN
                else:
                    f0 = rec['imm'][0] & 0xFFFFFFFF
                    # req.flags maps usage onto {rp_cont5, simult4,
                    # one_time3}
                    fl = ((f0 & 1) << 3) | ((f0 & 2) << 4) | \
                         ((f0 & 4) << 2)
                    xw = []
                    if self._cb_begin(d, fl, xw) != 'OK':
                        # record-chunk FULL -> UNKNOWN, no state move
                        out['result'] = VK_ERR_UNKNOWN
                    else:
                        out['arenaw'] += [(d['addr'], a, w)
                                          for a, w in xw]
                        self.setstate(hnd[cb_q], 0xF, CB_REC)
            elif cls == 'CB_END':
                if not (e['state'] & CB_REC) or d is None:
                    out['result'] = VK_ERR_UNKNOWN
                else:
                    d['flags'] = (d['flags'] & ~(1 << CBF_REC)) | \
                                 (1 << CBF_SEALED)
                    self._cbd_sync(d)
                    self.setstate(hnd[cb_q], 0xF, CB_EXEC)
            elif cls == 'CB_RESET':
                if e['state'] & CB_PEND:
                    # reset on an in-flight buffer waits out the drain
                    e['state'] = (e['state'] & ~0xF) | CB_EXEC
                if d is None:
                    out['result'] = VK_ERR_UNKNOWN
                else:
                    self._cb_reset(d)
                    self.setstate(hnd[cb_q], 0xF, 0)
            else:
                # §7b: pValues over 256 B joins the INVALID path
                if not (e['state'] & CB_REC) or \
                        (e['state'] & (CB_INV | CB_PEND)) or \
                        d is None or \
                        (ct in (session['T']['vkCmdPushConstants'],
                                session['T'].get('vkCmdPushConstants2', -1))
                         and rec['imm'][2] > 256) or \
                        (ct in (session['T'].get('vkCmdBindVertexBuffers'),
                                session['T'].get('vkCmdBindVertexBuffers2', -1))
                         and (rec['imm'][0] & 0xFFFF) +
                             (rec['imm'][1] & 0xFFFF) > 16):
                    out['result'] = VK_ERR_UNKNOWN
                    self.setstate(hnd[cb_q], 0xF, CB_INV)
                else:
                    rh = [0] * 4
                    rk = [0] * 4
                    rhi = 0
                    for i in range(8):
                        if i == cb_q or i not in self._lu_slots(rec) \
                                or not rec['q'][i] or rhi == 4:
                            continue
                        rh[rhi] = hnd[i]
                        rk[rhi] = rec['kind'][i]
                        rhi += 1
                    if ct in (session['T']['vkCmdBindDescriptorSets'],
                              session['T'].get('vkCmdBindDescriptorSets2', -1),
                              session['T']['vkCmdBindVertexBuffers'],
                              session['T'].get('vkCmdBindVertexBuffers2', -1)) \
                            and rec['blob'][0][1] >= 2 and rhi < 4:
                        k = (KIND['VkDescriptorSet']
                             if ct in (session['T']['vkCmdBindDescriptorSets'],
                                       session['T'].get(
                                           'vkCmdBindDescriptorSets2', -1))
                             else KIND['VkBuffer'])
                        st, s, be = self.resolve(blob_ids(0)[0], k)
                        if st == 'OK':
                            rh[rhi] = (be['gen'] << 16) | s
                            rk[rhi] = be['kind']
                            rhi += 1
                    if ct in (session['T'].get('vkCmdBeginRenderPass'),
                              session['T'].get('vkCmdBeginRenderPass2')):
                        # G1c: the staged keeps lead with the
                        # renderPass/framebuffer ids — both resolve
                        # into record handles[0..1] (a record-time
                        # miss stores a null handle, kind still set)
                        for bi, kn in ((0, KIND['VkRenderPass']),
                                       (1, KIND['VkFramebuffer'])):
                            idv = (rec['pay'][2 * bi] |
                                   (rec['pay'][2 * bi + 1] << 32)) \
                                if 2 * bi + 1 < len(rec['pay']) else 0
                            st2, s2, e2 = self.resolve(idv, kn)
                            rh[bi] = ((e2['gen'] << 16) | s2) \
                                if st2 == 'OK' else 0
                            rk[bi] = kn
                    recd = {'ctype': ct, 'flags': rec['flags'],
                            'handle': rh, 'kind': rk,
                            'imm': list(rec['imm'][:8]), 'spare': 0}
                    # conditional-rendering offset is a u64 operand
                    # riding q[2] like the indirect offset — imm[1:3]
                    # (flags stays imm[0], buffer resolves to handle[0])
                    if ct == session['T'].get('vkCmdBeginConditionalRenderingEXT', -1):
                        recd['imm'][1] = rec['q'][2] & 0xFFFFFFFF
                        recd['imm'][2] = (rec['q'][2] >> 32) & 0xFFFFFFFF
                    # §5a G3b-iii: the indirect operand's byte offset
                    # decodes into q[2] (u64) — the record carries it
                    # in imm[2:3] for the executor's aperture fetch
                    _ind_ids = (session['T'].get('vkCmdDrawIndirect', -1),
                                 session['T'].get('vkCmdDrawIndexedIndirect', -1),
                                 session['T'].get('vkCmdDispatchIndirect', -1),
                                 session['T'].get('vkCmdDrawIndirectCount', -1),
                                 session['T'].get('vkCmdDrawIndexedIndirectCount', -1))
                    if ct in _ind_ids:
                        recd['imm'][2] = rec['q'][2] & 0xFFFFFFFF
                        recd['imm'][3] = (rec['q'][2] >> 32) & 0xFFFFFFFF
                    # Count variants carry a second u64 — countBufferOffset
                    # decodes into q[4]; pack it into imm[4:5] so the
                    # executor/golden can locate the u32 draw count
                    if ct in (session['T'].get('vkCmdDrawIndirectCount', -1),
                              session['T'].get('vkCmdDrawIndexedIndirectCount', -1)):
                        recd['imm'][4] = rec['q'][4] & 0xFFFFFFFF
                        recd['imm'][5] = (rec['q'][4] >> 32) & 0xFFFFFFFF
                    # query u64 scalars ride q[] like the indirect offset:
                    # WriteTimestamp2 stage -> imm[1:3] (query stays
                    # imm[0]); CopyQueryPoolResults dstOffset/stride ->
                    # imm[3:7] (firstQuery/queryCount/flags stay
                    # imm[0:3])
                    if ct == session['T'].get('vkCmdWriteTimestamp2', -1):
                        recd['imm'][1] = rec['q'][1] & 0xFFFFFFFF
                        recd['imm'][2] = (rec['q'][1] >> 32) & 0xFFFFFFFF
                    elif ct == session['T'].get('vkCmdCopyQueryPoolResults',
                                                -1):
                        recd['imm'][3] = rec['q'][3] & 0xFFFFFFFF
                        recd['imm'][4] = (rec['q'][3] >> 32) & 0xFFFFFFFF
                        recd['imm'][5] = rec['q'][4] & 0xFFFFFFFF
                        recd['imm'][6] = (rec['q'][4] >> 32) & 0xFFFFFFFF
                    # vkCmdResetEvent2 stageMask is u64 (VkPipelineStageFlags2)
                    # riding q[2] — fold lo->imm[0], hi->imm[1].  The low 32
                    # stage bits are identical to VkPipelineStageFlags; the
                    # event replay's imm[1:7]==0 check then rejects hi!=0,
                    # fail-closing the sync2-only stages above bit31.
                    if ct == session['T'].get('vkCmdResetEvent2', -1):
                        recd['imm'][0] = rec['q'][2] & 0xFFFFFFFF
                        recd['imm'][1] = (rec['q'][2] >> 32) & 0xFFFFFFFF
                    # vkCmdBindDescriptorSets2 carries stageFlags (VkShaderStageFlags)
                    # in imm[0] where the base command carries pipelineBindPoint.
                    # Fold it to the same 0=graphics/1=compute bind point the
                    # replay path expects: graphics = stage bits 0..4
                    # (vertex..fragment = 0x1F), compute = bit5 (0x20).  Bits
                    # above 0x3F (mesh/task/ray/accel) and a graphics+compute
                    # mix are outside the bounded single-bind-point profile.
                    if ct in (session['T'].get('vkCmdBindDescriptorSets2', -1),
                              session['T'].get('vkCmdPushDescriptorSet2', -1)):
                        sf = rec['imm'][0] & 0xFFFFFFFF
                        gfx, cmp_ = sf & 0x1F, sf & 0x20
                        if (not sf or sf & ~0x3F or (gfx and cmp_)):
                            raise ValueError(
                                'descriptor-set2 stageFlags exceed bind-point profile')
                        recd['imm'][0] = 1 if cmp_ else 0
                    # §7b: BindDS streams resolved set handles then the
                    # dynamic offsets; PushConstants streams the staged
                    # words verbatim -- both through the payload chain
                    pwords = []
                    if ct in (session['T']['vkCmdBindDescriptorSets'],
                              session['T'].get('vkCmdBindDescriptorSets2', -1)):
                        # §12.3 F5: the record stream is {set handle,
                        # ndyn} pairs for each bound set followed by the
                        # verbatim dynamic-offset words — the pair lets
                        # cmdexec group the dyn window per set without
                        # re-reading the layouts.  §5a G3b-iii: sets
                        # past the 4-slot window (imm[1]=firstSet) are
                        # dropped, dyn words cap at 64, and the offsets
                        # sit after ALL staged set ids (2*orig nset).
                        # vkCmdBindDescriptorSets2 swaps pipelineBindPoint
                        # for stageFlags in imm[0] (unused here) and keeps
                        # firstSet/count/dynCount in the same imm slots.
                        nset = min(rec['imm'][2] & 0xFFFF,
                                   max(0, 4 - (rec['imm'][1] & 0xFFFF)))
                        ndyn = min(rec['imm'][3] & 0xFFFF, 64)
                        for i in range(nset):
                            sid = rec['pay'][2 * i] | \
                                (rec['pay'][2 * i + 1] << 32)
                            bst, bs, be = self.resolve(
                                sid, KIND['VkDescriptorSet'])
                            pwords.append(
                                ((be['gen'] << 16) | bs)
                                if bst == 'OK' else 0)
                            pwords.append((be['aux'] >> 25) & 0x1F
                                          if bst == 'OK' else 0)
                        for i in range(ndyn):
                            pwords.append(
                                rec['pay'][(rec['imm'][2] & 0xFFFF) * 2
                                           + i] & 0xFFFFFFFF)
                    elif ct in (session['T'].get('vkCmdBindVertexBuffers'),
                                session['T'].get('vkCmdBindVertexBuffers2', -1)):
                        # G1c: arena = [nbind resolved buffer handles]
                        # [nbind u64 offsets] — staged ids sit at
                        # 2b/2b+1, offsets verbatim at 2*nbind.  The *2
                        # form appends [sizes][strides] after the offsets;
                        # the executor reads the same 3*nb arena and
                        # ignores them (static-stride profile).
                        nb = rec['imm'][1] & 0xFFFF
                        for b in range(nb):
                            bid = (rec['pay'][2 * b] |
                                   (rec['pay'][2 * b + 1] << 32)) \
                                if 2 * b + 1 < len(rec['pay']) else 0
                            bst, bs, be = self.resolve(
                                bid, KIND['VkBuffer'])
                            pwords.append(
                                ((be['gen'] << 16) | bs)
                                if bst == 'OK' else 0)
                        for i in range(2 * nb):
                            pwords.append(
                                rec['pay'][2 * nb + i] & 0xFFFFFFFF
                                if 2 * nb + i < len(rec['pay']) else 0)
                    elif ct in (session['T'].get('vkCmdExecuteCommands'),
                                session['T'].get('vkCmdWaitEvents'),
                                session['T'].get('vkCmdWaitEvents2', -1)):
                        # §5a G3b-iii: imm[0] staged u64 ids re-resolve
                        # to one {gen,slot} handle word each — command
                        # buffers for ExecuteCommands, events for
                        # WaitEvents/WaitEvents2; a record-time miss stores
                        # 0 and the executor refuses it at replay
                        hkind = KIND['VkCommandBuffer'] \
                            if ct == session['T'].get(
                                'vkCmdExecuteCommands') \
                            else KIND['VkEvent']
                        for i in range(rec['imm'][0] & 0xFFFF):
                            idv = (rec['pay'][2 * i] |
                                   (rec['pay'][2 * i + 1] << 32)) \
                                if 2 * i + 1 < len(rec['pay']) else 0
                            bst, bs, be = self.resolve(idv, hkind)
                            pwords.append(
                                ((be['gen'] << 16) | bs)
                                if bst == 'OK' else 0)
                        if ct in (session['T'].get('vkCmdWaitEvents'),
                                  session['T'].get('vkCmdWaitEvents2', -1)):
                            # native profile: capture_barrier/capture_sync2
                            # has already canonicalized the retained barrier
                            # words trailing the event ids — for WaitEvents2
                            # that tail is the self-delimiting
                            # VkDependencyInfo block stream
                            pwords += [w & 0xFFFFFFFF for w in
                                       rec['pay'][2 * (rec['imm'][0]
                                                      & 0xFFFF):]]
                    elif ct in (session['T']['vkCmdPushConstants'],
                                session['T'].get('vkCmdPushConstants2', -1)):
                        pwords = [w & 0xFFFFFFFF for w in rec['pay']]
                    elif ct in (session['T'].get('vkCmdBeginRenderPass'),
                                session['T'].get('vkCmdBeginRenderPass2'),
                                session['T'].get('vkCmdSetViewport'),
                                session['T'].get('vkCmdSetScissor'),
                                session['T'].get('vkCmdSetViewportWithCount'),
                                session['T'].get('vkCmdSetScissorWithCount'),
                                session['T'].get('vkCmdSetBlendConstants'),
                                session['T'].get('vkCmdBindIndexBuffer'),
                                session['T'].get('vkCmdBindIndexBuffer2'),
                                session['T']['vkCmdPipelineBarrier'],
                                session['T'].get('vkCmdPipelineBarrier2', -1),
                                session['T'].get('vkCmdSetEvent2', -1),
                                session['T']['vkCmdCopyBuffer'],
                                session['T'].get('vkCmdCopyBuffer2', -1),
                                session['T']['vkCmdFillBuffer'],
                                session['T']['vkCmdUpdateBuffer'],
                                session['T']['vkCmdCopyBufferToImage'],
                                session['T'].get('vkCmdCopyBufferToImage2', -1),
                                session['T']['vkCmdCopyImageToBuffer'],
                                session['T'].get('vkCmdCopyImageToBuffer2', -1),
                                session['T']['vkCmdCopyImage'],
                                session['T'].get('vkCmdCopyImage2', -1),
                                session['T'].get('vkCmdBlitImage', -1),
                                session['T'].get('vkCmdBlitImage2', -1),
                                session['T'].get('vkCmdResolveImage', -1),
                                session['T'].get('vkCmdResolveImage2', -1),
                                session['T']['vkCmdClearColorImage'],
                                session['T'][
                                    'vkCmdClearDepthStencilImage'],
                                session['T'].get('vkCmdPushDescriptorSet', -1),
                                session['T'].get('vkCmdPushDescriptorSet2', -1)):
                        # §12.3 C/5a + C/5b + G1c/G2a: xfer and
                        # dynamic-state operand payloads stream
                        # verbatim — the engine replays them from the
                        # payload chunk chain at pay_base = imm[7]
                        pwords = [w & 0xFFFFFFFF for w in rec['pay']]
                    # §5a G3b-iii: APPEND through the chunk chains —
                    # a rejected append may still have linked a fresh
                    # record chunk before the payload alloc failed, so
                    # emit the collected writes either way
                    xw = []
                    st2 = self._cb_append(d, recd, pwords, xw)
                    out['arenaw'] += [(d['addr'], a, w)
                                      for a, w in xw]
                    if st2 != 'OK':
                        # chain FULL/PAY_FULL: the record is dropped,
                        # the buffer goes INVALID
                        out['result'] = VK_ERR_UNKNOWN
                        self.setstate(hnd[cb_q], 0xF, CB_INV)
                    else:
                        out['record'] = recd

        elif cls == 'SUBMIT':
            fs = next((i for i in range(8)
                       if rec['qv'] >> i & 1 and rec['role'][i] == 3
                       and rec['q'][i]), -1)
            fslot = -1
            if fs >= 0:
                fe = ent_of(fs)
                if fe is not None and (fe['aux'] & 0xFF) < self.FENCES:
                    fslot = fe['aux'] & 0xFF
            cbs = []
            pins = []
            for idv in blob_ids(1):
                st, s, e = self.resolve(idv, KIND['VkCommandBuffer'])
                # a PENDING element means its owner submission is still
                # in flight — the RTL waits for the drain then re-reads
                # the entry, by which point cmdexec's StCbRes has
                # restored EXECUTABLE (a resubmit is legal)
                if st == 'OK' and (e['state'] & CB_PEND):
                    e['state'] = (e['state'] & ~0xF) | CB_EXEC
                if st != 'OK' or not (e['state'] & CB_EXEC) or \
                        (e['aux'] >> 32) == 0 or s not in self.cbd:
                    # §7b/§5a G3b-iii: reject the ELEMENT, not the
                    # submission — the resolvable buffers still run
                    # (Mesa's feedback CB fills the slot the guest
                    # polls); the fence completes DEVICE_LOST below
                    out['result'] = VK_ERR_UNKNOWN
                    continue
                cbs.append((s, e, s))
            if not cbs:
                out['result'] = VK_ERR_UNKNOWN
            else:
                work = []
                # §5a G3b-iii chunked submission: the RTL pushes one
                # apu_cmdexec_submit_t per <=4 resolved buffers, in
                # order; only the last chunk carries the fence.
                # Single-queue in-order execution makes the split
                # invisible to the guest.
                for ci in range(0, len(cbs), 4):
                    chunk = cbs[ci:ci + 4]
                    lost_any = False
                    self.pushed += 1
                    for s, e, aux in chunk:
                        e['state'] = CB_PEND
                        pins.append(s)
                        # §7b/5a-ii: replay the buffer's records the
                        # way cmdexec does; a failed assembly marks the
                        # submission lost and no work is issued.
                        # §5a G3b-iii: a CmdWaitEvents on an unset
                        # event STALLS the submission — it stays
                        # outstanding until a host vkSetEvent kicks
                        # the replay
                        lost = self._disp_assembly_lost(session, aux)
                        if isinstance(lost, list):
                            need, rstate = lost
                            self._ev_holds.append(dict(
                                need=need, st=rstate, s=aux,
                                out=len(self.outstanding),
                                done=False, lost=False))
                            lost = False
                        lost_any |= lost
                        if not lost:
                            # G1c: the work sequence includes the
                            # internal render-pass CLEAR items (they
                            # ride the work port at the BeginRP spot)
                            work.extend(self.aux_work.get(aux, []))
                        # PIN via cmdexec (at submit)
                        e['pins'] += 1
                    self.outstanding.append(
                        (fslot if ci + 4 >= len(cbs) else -1,
                         chunk, lost_any))
                out['work'] = work
                # pins are held by the executor until completion;
                # the TB must not retire them out from under the
                # front (deterministic PINNED arm)
                self.work_hold = True
            # §7b exception contract: a submit rejected before it
            # reaches the executor still completes the fence it
            # carried — vnfront pulses ex_fence_fail and cmdexec
            # marks the slot signaled+lost, so the guest's fence
            # wait returns DEVICE_LOST instead of hanging
            if out['result'] != VK_OK and fslot >= 0:
                self.fence_sig |= 1 << fslot
                self.fence_lost |= 1 << fslot
            # (work list also covers pins for the pinned-destroy arm)

        elif cls == 'WAIT':
            wt = {session['T']['vkDeviceWaitIdle']: 'idle',
                  session['T']['vkQueueWaitIdle']: 'idle',
                  session['T']['vkWaitForFences']: 'wait',
                  session['T']['vkResetFences']: 'clr',
                  session['T']['vkGetFenceStatus']: 'stat'}[ct]
            if wt in ('idle', 'wait'):
                # model: the executor finishes all outstanding work by
                # the time the wait completes — except submissions
                # still stalled on a CmdWaitEvents poll, whose fence
                # stays unsignaled until the release lands
                held = {h['out'] for h in self._ev_holds
                        if not h['done']}
                newout = []
                remap = {}
                for oi, (fslot, cbs, lost) in enumerate(
                        self.outstanding):
                    if oi in held:
                        remap[oi] = len(newout)
                        newout.append((fslot, cbs, lost))
                        continue
                    lost = lost or any(
                        h['lost'] for h in self._ev_holds
                        if h['out'] == oi)
                    for s, e, _aux in cbs:
                        e['pins'] -= 1
                        # §12.3 3d-d: execution completion restores
                        # EXECUTABLE (cmdexec StCbRes) — a resubmit
                        # after the fence is legal and ubiquitous
                        e['state'] = (e['state'] & ~0xF) | CB_EXEC
                    if fslot >= 0:
                        self.fence_sig |= 1 << fslot
                        if lost:
                            self.fence_lost |= 1 << fslot
                self.outstanding = newout
                for h in self._ev_holds:
                    if not h['done']:
                        h['out'] = remap[h['out']]
                # done holds always complete with their entry here —
                # only the still-stalled ones carry forward
                self._ev_holds = [h for h in self._ev_holds
                                  if not h['done']]
                if wt == 'wait':
                    mask = 0
                    for idv in blob_ids(0):
                        st, s, e = self.resolve(idv, KIND['VkFence'])
                        if st != 'OK' or (e['aux'] & 0xFF) >= self.FENCES:
                            out['result'] = VK_ERR_UNKNOWN
                            break
                        mask |= 1 << (e['aux'] & 0xFF)
                    else:
                        if self.fence_lost & mask:
                            out['result'] = VK_ERR_LOST
                        elif ((self.fence_sig & mask) == mask
                              if rec['imm'][1]
                              else (self.fence_sig & mask)):
                            out['result'] = VK_OK
                        else:
                            out['result'] = VK_NOT_READY
            elif wt == 'clr':
                for idv in blob_ids(0):
                    st, s, e = self.resolve(idv, KIND['VkFence'])
                    if st != 'OK' or (e['aux'] & 0xFF) >= self.FENCES:
                        out['result'] = VK_ERR_UNKNOWN
                        break
                    self.fence_sig &= ~(1 << (e['aux'] & 0xFF))
                    self.fence_lost &= ~(1 << (e['aux'] & 0xFF))
            else:
                fs = lu[1]
                fe = ent_of(fs)
                s = fe['aux'] & 0xFF if fe is not None else 0xFF
                if s >= self.FENCES:
                    out['result'] = VK_ERR_UNKNOWN
                elif self.fence_lost >> s & 1:
                    out['result'] = VK_ERR_LOST
                else:
                    out['result'] = (VK_OK if self.fence_sig >> s & 1
                                     else VK_NOT_READY)

        elif cls == 'POOL_RESET':
            if ct == session['T']['vkResetDescriptorPool']:
                # §12.3 F5-d: RETIRE_KIDS marks the minted sets dead
                # (they share the pool's arena, so nothing per-set is
                # returned); epoch++ stays as defence in depth;
                # {nsets,bump} -> 0 reclaims the store
                ph = hnd[lu[1]] if len(lu) > 1 else 0
                st, _ps, pe = self.resolve(ph,
                                           KIND['VkDescriptorPool'])
                if st != 'OK':
                    out['result'] = VK_ERR_UNKNOWN
                else:
                    self.retire_kids(_ps, KIND['VkDescriptorPool'])
                    pe['state'] = ((pe['state'] & 0xFFFF0000) |
                                   ((pe['state'] + 1) & 0xFFFF))
                    pe['aux'] &= 0xFFFFFFFF
                    # §5a G3b-iii: a FREE_DESCRIPTOR_SET pool's free
                    # list resets to empty — the whole record store is
                    # bump space again
                    if (pe['size'] >> 32) & 0xFFFFFFFF:
                        flb = ((pe['size'] >> 48) & 0xFFFF) << 6
                        self.pay[flb] = 0
                        out['payw'].append((flb, 0))
            else:
                # vkResetCommandPool — §5a G3b-iii: cmdrec RESET_POOL
                # streams each chained descriptor (chains freed,
                # flags keep SECONDARY) and vnfront clears each
                # buffer's ObjTab state.  The pool is the SECOND
                # LOOKUP slot (device is first) — same as the
                # descriptor-pool arm's hnd[lu[1]]
                par = hnd[lu[1]] if len(lu) > 1 else 0
                pst, ps_, pe = self.resolve(par, KIND['VkCommandPool'])
                if pst != 'OK':
                    out['result'] = VK_ERR_UNKNOWN
                else:
                    c = (pe['aux'] >> 32) & 0xFFFFFFFF
                    while c:
                        d = self.cbd_by_addr.get(c)
                        if d is not None:
                            self._cb_reset(d)
                            e2 = self.ent[d['slot']]
                            if e2 is not None:
                                e2['state'] &= ~0xF
                        c = self.pay.get(c + CBD_PNEXT, 0)

        elif cls == 'EVENT':
            # §5a G3b-iii: host event ops — the event rides the second
            # LOOKUP/OPTIONAL slot (device first); Set/Reset write
            # state[0], GetEventStatus replies SET(3)/RESET(4)
            es = lu[1] if len(lu) > 1 else -1
            if es < 0:
                out['result'] = VK_ERR_UNKNOWN
            elif ct == session['T'].get('vkResetQueryPool'):
                # host query-pool reset — same semantic as the
                # vkCmdResetQueryPool replay arm in _qry_op_apply:
                # clear qslots[first:first+count] and drop qopen
                # membership.  firstQuery->imm[0], queryCount->imm[1]
                # (U32 args pack in order, mirroring the cmd record).
                ee = ent_of(es)
                slots = ee.get('qslots') if ee is not None else None
                if slots is not None:
                    qopen = ee.setdefault('qopen', set())
                    first = rec['imm'][0] & 0xFFFFFFFF
                    cnt = rec['imm'][1] & 0xFFFFFFFF
                    if first + cnt <= len(slots):
                        for i in range(first, first + cnt):
                            slots[i] = None
                            qopen.discard(i)
            elif ct == session['T'].get('vkGetEventStatus'):
                ee = ent_of(es)
                out['result'] = 3 if (ee['state'] & 1) else 4
            else:
                ee = ent_of(es)
                ee['state'] = (ee['state'] & ~1) | \
                    (1 if ct == session['T'].get('vkSetEvent') else 0)
                if ct == session['T'].get('vkSetEvent'):
                    self._ev_kick(session)

        # gate the TB work port from a successful submit until the
        # first WAIT command, so command-buffer pins stay held for the
        # duration a negative arm may probe them
        out['gate'] = self.work_hold and cls != 'WAIT'
        if cls == 'WAIT':
            self.work_hold = False
        self._reply(out, words, rec, rep_sim, info, ew)
        return out

    def _reply(self, out, words, rec, rep_sim, info, ew):
        if rec['fault'] or not info['reply_id'] or \
                not (rec['flags'] & 1) or not (info['act']['flags'] & 1):
            out['rep'] = []
            return
        pos = [0]

        def supply(mpc, n, op, a, b, note):
            w = ew[pos[0]:pos[0] + n]
            w += [0] * (n - len(w))
            pos[0] += n
            if __import__('os').environ.get('VN_REPLY_TRACE'):
                print('    exec_src mpc=%d n=%d op=%s -> %s'
                      % (mpc, n, op,
                         ' '.join('%08x' % (x & 0xFFFFFFFF) for x in w)))
            return w
        out['rep'] = rep_sim.run(words, rec, out['result'], supply,
                                 null_mask=out['null_mask'])

    def _query_results(self, pe, dev, first, count, flags, size, stride):
        """vkGetQueryPoolResults oracle — mirrors
        vn_native_submit._query_results.  Returns (VkResult, exec
        words): exec[0] is the needed byte count and exec[1:] the
        packed u64 result records the REXBUF pData reply consumes
        (the out-blob wire carries only a byte count, so the host
        copies the reply payload into pData).  Device loss is not
        modelled on this path and WAIT cannot block a single-shot
        session, so an unpublished WAIT reports NOT_READY."""
        if pe is None or pe['parent'] != (dev & 0xFFFF):
            return VK_ERR_UNKNOWN, []
        pool_size = pe.get('size')
        slots = pe.get('qslots')
        pool_type = pe['aux'] & 0xFF
        if (pool_type not in (0, 1, 2) or type(pool_size) is not int or
                not isinstance(slots, list) or len(slots) != pool_size):
            return VK_ERR_UNKNOWN, []
        # VK_QUERY_RESULT_64_BIT (0x1) is required; WAIT (0x2) and
        # WITH_AVAILABILITY (0x8) are admitted; PARTIAL/unknown refuse
        if flags & ~0xB or not flags & 0x1:
            return VK_ERR_FEATURE, []
        # statistics pools return one u64 per spec-bit counter (mask
        # restricted to {0,1,2,7} at create); other types one u64
        smask = (pe['aux'] & 0xFFFFFFFF) >> 8
        counters = (sum(1 for b in range(11) if (smask >> b) & 1)
                    if pool_type == 1 else 1)
        record_bytes = counters * 8 + (8 if flags & 0x8 else 0)
        packed = stride if stride else record_bytes
        if packed < record_bytes or (count > 1 and packed % 8):
            return VK_ERR_VALIDATION_FAILED, []
        needed = count * packed
        if first + count > pool_size or size < needed:
            return VK_ERR_VALIDATION_FAILED, []
        unavailable = any(slots[first + i] is None
                          for i in range(count))
        out = [needed]
        for i in range(count):
            slot = slots[first + i]
            present = slot is not None
            if pool_type == 1:
                values = slot if present else [0] * counters
                for value in values:
                    out += [value & 0xFFFFFFFF, (value >> 32) & 0xFFFFFFFF]
            else:
                value = slot if present else 0
                out += [value & 0xFFFFFFFF, (value >> 32) & 0xFFFFFFFF]
            if flags & 0x8:
                # u64 availability: low word 0/1, high word 0
                out += [1 if present else 0, 0]
            out += [0] * ((packed - record_bytes) // 4)
        return (VK_NOT_READY if unavailable else VK_OK), out

    def exec_kind(self, ct):
        T = self.m.cmd_info
        nm = {v['type_id']: k for k, v in T.items()}
        name = nm.get(ct, '')
        if 'GetBufferMemoryRequirements' in name:
            return 'BUFREQ'
        if 'GetImageMemoryRequirements' in name:
            return 'IMGREQ'
        if name == 'vkEnumeratePhysicalDevices':
            return 'ENUMPD'
        if name == 'vkEnumerateDeviceExtensionProperties':
            return 'ENUMEXT'
        if name == 'vkGetPhysicalDeviceQueueFamilyProperties2':
            return 'ENUMQF2'
        if name == 'vkEnumeratePhysicalDeviceGroups':
            return 'ENUMQGRP'
        if name == 'vkGetPhysicalDeviceExternalBufferProperties':
            return 'EXTBUF'
        if name in ('vkGetPhysicalDeviceExternalFenceProperties',
                    'vkGetPhysicalDeviceExternalSemaphoreProperties'):
            return 'EXTZERO'
        if name == 'vkGetPhysicalDeviceSparseImageFormatProperties2':
            return 'SPARSE'
        if name in ('vkGetPhysicalDeviceFormatProperties',
                    'vkGetPhysicalDeviceFormatProperties2'):
            return 'FMT'
        if name == 'vkGetPhysicalDeviceImageFormatProperties2':
            return 'IMGFMT'
        if name == 'vkGetImageSubresourceLayout':
            return 'IMGSUB'
        if name == 'vkGetMemoryResourcePropertiesMESA':
            return 'MRES'
        if name == 'vkGetQueryPoolResults':
            return 'QRESULTS'
        return 'NONE'

    def is_work(self, ct):
        nm = {v['type_id']: k for k, v in self.m.cmd_info.items()}
        name = nm.get(ct, '')
        # §5a G3b-iii: ExecuteCommands is a control-flow record, not a
        # work item — cmdexec replays the listed secondaries in place
        return name.startswith('vkCmd') and \
            any(name.startswith('vkCmd' + p) for p in
                ('Draw', 'Dispatch', 'Copy', 'Fill', 'Update',
                 'Clear', 'Blit', 'Resolve'))


def sess_rec_words(recd):
    """apu_cmdrec_rec_t -> 16 words, word i = bits [32*i +: 32]."""
    v = recd['spare']
    for i in range(8):
        v |= (recd['imm'][i] & 0xFFFFFFFF) << (32 + 32 * i)
    for i in range(4):
        v |= (recd['kind'][i] & 0xFF) << (288 + 8 * i)
    for i in range(4):
        v |= (recd['handle'][i] & 0xFFFFFFFF) << (320 + 32 * i)
    v |= (recd['flags'] & 0xFFFFFFFF) << 448
    v |= (recd['ctype'] & 0xFFFFFFFF) << 480
    return [(v >> (32 * i)) & 0xFFFFFFFF for i in range(16)]


def build_session(model, asm, sim, rep_sim, enc, gen, rng,
                  pay_words=PAY_WORDS, kind='main'):
    """-> (steps, instances).  Each step: {name, words, out, reset}."""
    # Corpus fixtures belong to vector generation, not native model imports.
    SPV_SESSION = spv_words('bufcopy')
    SPV_SESSION_B = len(SPV_SESSION) * 4
    m = model
    fm = FrontModel(model, asm, pay_words=pay_words)
    T = {n: i['type_id'] for n, i in m.cmd_info.items()}
    for t in m.reg.type_table.values():
        if t.category == vkxml.VkType.HANDLE:
            KIND[t.name] = m.kind(t.name)

    ses = {'T': T}
    cmds = []
    nid = [0x1000_0000_0000]

    def newid():
        nid[0] += 0x1000_0001
        return nid[0]

    def struct(tyname, **kw):
        ty = m.reg.type_table[tyname]
        d = gen.gen_struct(ty)
        d.update(kw)
        return d

    def cmd(name, reset=False, **over):
        ty = next(t for t in
                  m.gen.supported_types[vkxml.VkType.COMMAND]
                  if t.name == name)
        a = gen.gen_command(name)
        a.update(over)
        if m.cmd_info[name]['act']['flags'] & 1:
            a['_flags'] = 1
        if reset:
            fm.reset()
        words = enc.command(ty, a)
        rec = sim.run(words)
        out = fm.step(name, ty, words, rec, rep_sim, ses)
        cmds.append({'name': name, 'ty': ty, 'args': a, 'words': words,
                     'rec': rec, 'out': out, 'reset': reset,
                     'live': fm.live_cnt})
        return out

    I = {k: newid() for k in
         ('inst', 'pd', 'dev', 'queue', 'mem', 'buf', 'img', 'sm', 'dsl',
          'pl', 'pipe', 'dp', 'ds', 'ds2', 'cp', 'cb', 'fen')}

    if kind == 'payfull':
        # §7b ObjPay-FULL arm.  VkDescriptorSetLayoutBinding is bound-
        # capped at 64 elements, so a single layout can stage at most
        # 1+4*64 = 257 words (5 chunks).  At --paywords 512 (8 chunks):
        # dsl_a takes 5, dsl_b needs 5 with only 3 free -> OOM, dsl_c
        # (2 chunks) still fits and proves the allocator keeps working.
        if pay_words != 512:
            raise SystemExit('--payfull-session expects --paywords 512')
        P = {k: newid() for k in ('inst', 'pd', 'dev', 'dla', 'dlb',
                                  'dlc')}
        cmd('vkCreateInstance', pInstance=P['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=P['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[P['pd']])
        cmd('vkCreateDevice', physicalDevice=P['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=P['dev'])

        def dsl_ci(n):
            return struct(
                'VkDescriptorSetLayoutCreateInfo', bindingCount=n,
                pBindings=[struct('VkDescriptorSetLayoutBinding',
                                  binding=i & 0x3F, descriptorType=7,
                                  descriptorCount=1, stageFlags=0x20,
                                  pImmutableSamplers=[])
                           for i in range(n)])

        cmd('vkCreateDescriptorSetLayout', device=P['dev'],
            pCreateInfo=dsl_ci(64), pSetLayout=P['dla'])
        cmd('vkCreateDescriptorSetLayout', device=P['dev'],
            pCreateInfo=dsl_ci(64), pSetLayout=P['dlb'])
        cmd('vkCreateDescriptorSetLayout', device=P['dev'],
            pCreateInfo=dsl_ci(24), pSetLayout=P['dlc'])
        cmd('vkDestroyDescriptorSetLayout', device=P['dev'],
            descriptorSetLayout=P['dlc'])
        cmd('vkDestroyDescriptorSetLayout', device=P['dev'],
            descriptorSetLayout=P['dla'])
        cmd('vkDestroyDescriptorSetLayout', device=P['dev'],
            descriptorSetLayout=P['dlb'])
        cmd('vkDestroyDevice', device=P['dev'])
        cmd('vkDestroyInstance', instance=P['inst'])
        return cmds, fm

    if kind == 'bindfull':
        # §12.3 3d-d: bind-time ALLOC_HI exhaustion.  Two type-1 binds
        # take 12 MiB each top-down in the 24 MiB guest window; the
        # third cannot fit and the whole vkBindBufferMemory fails
        # VK_ERROR_OUT_OF_DEVICE_MEMORY.  m2's failed bind leaves it
        # UNBACKED: after m1's DEVBACKED extent is freed the same bind
        # succeeds — a failed bind publishes no partial state.
        P = {k: newid() for k in
             ('inst', 'pd', 'dev', 'm0', 'm1', 'm2',
              'b0', 'b1', 'b2')}
        cmd('vkCreateInstance', pInstance=P['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=P['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[P['pd']])
        cmd('vkCreateDevice', physicalDevice=P['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=P['dev'])
        for i in range(3):
            cmd('vkAllocateMemory', device=P['dev'],
                pAllocateInfo=struct(
                    'VkMemoryAllocateInfo',
                    allocationSize=0x00C00000,   # 12 MiB
                    memoryTypeIndex=1, pNext=[]),
                pMemory=P['m%d' % i])
            cmd('vkCreateBuffer', device=P['dev'],
                pCreateInfo=struct('VkBufferCreateInfo', size=4096,
                                   usage=0x61, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                pBuffer=P['b%d' % i])
            cmd('vkGetBufferMemoryRequirements', device=P['dev'],
                buffer=P['b%d' % i],
                pMemoryRequirements=struct('VkMemoryRequirements'))
            cmd('vkBindBufferMemory', device=P['dev'],
                buffer=P['b%d' % i], memory=P['m%d' % i],
                memoryOffset=0)
        # unbind+free m1's DEVBACKED extent, then the previously-
        # refused bind succeeds — proves m2 stayed UNBACKED through
        # the miss
        cmd('vkDestroyBuffer', device=P['dev'], buffer=P['b1'])
        cmd('vkFreeMemory', device=P['dev'], memory=P['m1'])
        cmd('vkBindBufferMemory', device=P['dev'],
            buffer=P['b2'], memory=P['m2'], memoryOffset=0)
        for i in (0, 2):
            cmd('vkDestroyBuffer', device=P['dev'], buffer=P['b%d' % i])
            cmd('vkFreeMemory', device=P['dev'], memory=P['m%d' % i])
        cmd('vkDestroyDevice', device=P['dev'])
        cmd('vkDestroyInstance', instance=P['inst'])
        return cmds, fm

    if kind == 'bvw':
        # vkCreateBufferView/vkDestroyBufferView session: exercises the
        # kind-9 ALLOC path (RTL StBufVwCk).  A bound type-1 memory backs
        # buf; buf2 stays unbound.  Valid whole-size/explicit views
        # succeed; OOB/unaligned/zero-range/bad-format ->
        # VK_ERROR_FORMAT_NOT_SUPPORTED; unbound -> VK_ERROR_UNKNOWN.
        # Destroy is kind-agnostic RETIRE.  The {size,aux} packing is
        # consumed by descriptor types 4/5, whose RTL write path is a
        # separate increment, so this vector locks the validation/result
        # codes only.
        P = {k: newid() for k in
             ('inst', 'pd', 'dev', 'mem', 'buf', 'buf2',
              'dsl', 'pool', 'dset')}
        cmd('vkCreateInstance', pInstance=P['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=P['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[P['pd']])
        cmd('vkCreateDevice', physicalDevice=P['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=P['dev'])
        cmd('vkAllocateMemory', device=P['dev'],
            pAllocateInfo=struct(
                'VkMemoryAllocateInfo', allocationSize=0x10000,
                memoryTypeIndex=1, pNext=[]),
            pMemory=P['mem'])
        for tag in ('buf', 'buf2'):
            cmd('vkCreateBuffer', device=P['dev'],
                pCreateInfo=struct(
                    'VkBufferCreateInfo', size=0x8000, usage=0x61,
                    sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[]),
                pBuffer=P[tag])
        cmd('vkBindBufferMemory', device=P['dev'], buffer=P['buf'],
            memory=P['mem'], memoryOffset=0)
        # descriptor set with one UNIFORM_TEXEL_BUFFER(4) binding so the
        # pTexelBufferView -> record path (word3=texdid) is exercised
        cmd('vkCreateDescriptorSetLayout', device=P['dev'],
            pCreateInfo=struct(
                'VkDescriptorSetLayoutCreateInfo', flags=0,
                bindingCount=1,
                pBindings=[struct(
                    'VkDescriptorSetLayoutBinding', binding=0,
                    descriptorType=4, descriptorCount=1,
                    stageFlags=0x20, pImmutableSamplers=[])]),
            pSetLayout=P['dsl'])
        cmd('vkCreateDescriptorPool', device=P['dev'],
            pCreateInfo=struct(
                'VkDescriptorPoolCreateInfo', flags=0, maxSets=1,
                poolSizeCount=1,
                pPoolSizes=[struct('VkDescriptorPoolSize',
                                    type=4, descriptorCount=1)]),
            pDescriptorPool=P['pool'])
        cmd('vkAllocateDescriptorSets', device=P['dev'],
            pAllocateInfo=struct(
                'VkDescriptorSetAllocateInfo',
                descriptorPool=P['pool'], descriptorSetCount=1,
                pSetLayouts=[P['dsl']]),
            pDescriptorSets=[P['dset']])

        WHOLE = 0xFFFFFFFFFFFFFFFF
        kept = []

        def bv(buf, fmt, off, rng):
            v = newid()
            cmd('vkCreateBufferView', device=P['dev'],
                pCreateInfo=struct(
                    'VkBufferViewCreateInfo', buffer=buf, format=fmt,
                    offset=off, range=rng),
                pView=v)
            return v

        kept.append(bv(P['buf'], 37, 0, WHOLE))    # whole-size -> extent
        kept.append(bv(P['buf'], 37, 256, 512))    # explicit off+range
        kept.append(bv(P['buf'], 37, 0, 0x100))   # small explicit
        bv(P['buf'], 37, 0, 0x9000)                # range past extent
        bv(P['buf'], 37, 0x7F00, 0x200)            # off+range escape
        bv(P['buf'], 0, 0, 0x100)                  # unsupported format
        bv(P['buf2'], 37, 0, 0x100)                # unbound -> UNKNOWN
        bv(P['buf'], 37, 2, 0x100)                 # unaligned offset
        bv(P['buf'], 37, 0, 0)                     # zero range
        # descriptor-write arm: a live view -> pTexelBufferView record
        # {mh, esz=view_rng, (elok<<8)|4, texdid@+12, eb=bind_off+off}
        v_desc = bv(P['buf'], 37, 256, 512)
        cmd('vkUpdateDescriptorSets', device=P['dev'],
            descriptorWriteCount=1, descriptorCopyCount=0,
            pDescriptorCopies=[],
            pDescriptorWrites=[struct(
                'VkWriteDescriptorSet', pNext=[],
                dstSet=P['dset'], dstBinding=0, dstArrayElement=0,
                descriptorCount=1, descriptorType=4,
                pImageInfo=[], pTexelBufferView=[v_desc],
                pBufferInfo=[])])
        for v in kept + [v_desc]:
            cmd('vkDestroyBufferView', device=P['dev'], bufferView=v)
        cmd('vkFreeDescriptorSets', device=P['dev'],
            descriptorPool=P['pool'], descriptorSetCount=1,
            pDescriptorSets=[P['dset']])
        cmd('vkDestroyDescriptorPool', device=P['dev'],
            descriptorPool=P['pool'])
        cmd('vkDestroyDescriptorSetLayout', device=P['dev'],
            descriptorSetLayout=P['dsl'])
        cmd('vkDestroyBuffer', device=P['dev'], buffer=P['buf'])
        cmd('vkDestroyBuffer', device=P['dev'], buffer=P['buf2'])
        cmd('vkFreeMemory', device=P['dev'], memory=P['mem'])
        cmd('vkDestroyDevice', device=P['dev'])
        cmd('vkDestroyInstance', instance=P['inst'])
        return cmds, fm

    if kind == 'varcount':
        # DI-H2 variableDescriptorCount: a layout whose highest-numbered
        # binding (binding=1) carries VARIABLE_DESCRIPTOR_COUNT_BIT (0x8)
        # via VkDescriptorSetLayoutBindingFlagsCreateInfo, then two sets
        # allocated with different actual counts through
        # VkDescriptorSetVariableDescriptorCountAllocateInfo.  set0 asks
        # for 3, set1 for 5 (both <= the layout max of 8): their record
        # slices must size by ACTUAL, not max.
        P = {k: newid() for k in ('inst', 'pd', 'dev', 'dsl', 'pool',
                                  'dset', 'dset2')}
        cmd('vkCreateInstance', pInstance=P['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=P['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[P['pd']])
        cmd('vkCreateDevice', physicalDevice=P['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=P['dev'])
        cmd('vkCreateDescriptorSetLayout', device=P['dev'],
            pCreateInfo=struct(
                'VkDescriptorSetLayoutCreateInfo', flags=0, bindingCount=2,
                pBindings=[
                    struct('VkDescriptorSetLayoutBinding', binding=0,
                           descriptorType=6, descriptorCount=4,
                           stageFlags=0x20, pImmutableSamplers=[]),
                    struct('VkDescriptorSetLayoutBinding', binding=1,
                           descriptorType=7, descriptorCount=8,
                           stageFlags=0x20, pImmutableSamplers=[])],
                pNext=[struct(
                    'VkDescriptorSetLayoutBindingFlagsCreateInfo',
                    bindingCount=2, pBindingFlags=[0, 8])]),
            pSetLayout=P['dsl'])
        cmd('vkCreateDescriptorPool', device=P['dev'],
            pCreateInfo=struct(
                'VkDescriptorPoolCreateInfo', flags=0, maxSets=2,
                poolSizeCount=2,
                pPoolSizes=[struct('VkDescriptorPoolSize', type=6,
                                    descriptorCount=8),
                            struct('VkDescriptorPoolSize', type=7,
                                    descriptorCount=16)]),
            pDescriptorPool=P['pool'])
        cmd('vkAllocateDescriptorSets', device=P['dev'],
            pAllocateInfo=struct(
                'VkDescriptorSetAllocateInfo',
                descriptorPool=P['pool'], descriptorSetCount=2,
                pSetLayouts=[P['dsl'], P['dsl']],
                pNext=[struct(
                    'VkDescriptorSetVariableDescriptorCountAllocateInfo',
                    descriptorSetCount=2, pDescriptorCounts=[3, 5])]),
            pDescriptorSets=[P['dset'], P['dset2']])
        cmd('vkDestroyDescriptorPool', device=P['dev'],
            descriptorPool=P['pool'])
        cmd('vkDestroyDescriptorSetLayout', device=P['dev'],
            descriptorSetLayout=P['dsl'])
        cmd('vkDestroyDevice', device=P['dev'])
        cmd('vkDestroyInstance', instance=P['inst'])
        return cmds, fm

    if kind == 'cbfull':
        # W3.5 wedge characterization: the command-buffer arena holds
        # CB_BUFS=16 slots.  Slot 17's vkAllocateCommandBuffers reply
        # carries OOM; a vkQueueSubmit still referencing the phantom
        # handle resolves to VK_ERROR_UNKNOWN at StResCpl and pushes
        # nothing to the executor — the §7b exception contract then
        # completes the submit's fence DEVICE_LOST (previously the
        # fence simply never armed — the guest's fence-wait wedge).
        # vkGetFenceStatus proves the lost edge lands; the arm then
        # frees the 16 slots and re-allocs to prove the arena drains.
        P = {k: newid() for k in
             ('inst', 'pd', 'dev', 'queue', 'cp', 'fen')}
        cmd('vkCreateInstance', pInstance=P['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=P['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[P['pd']])
        cmd('vkCreateDevice', physicalDevice=P['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=P['dev'])
        cmd('vkGetDeviceQueue', device=P['dev'], queueFamilyIndex=0,
            queueIndex=0, pQueue=P['queue'])
        cmd('vkCreateCommandPool', device=P['dev'],
            pCreateInfo=struct('VkCommandPoolCreateInfo',
                               queueFamilyIndex=0),
            pCommandPool=P['cp'])
        cbs = [newid() for _ in range(17)]
        for i in range(17):
            cmd('vkAllocateCommandBuffers', device=P['dev'],
                pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                                     commandPool=P['cp'], level=0,
                                     commandBufferCount=1),
                pCommandBuffers=[cbs[i]])
        cmd('vkCreateFence', device=P['dev'],
            pCreateInfo=struct('VkFenceCreateInfo', flags=0),
            pFence=P['fen'])
        cmd('vkQueueSubmit', queue=P['queue'], submitCount=1,
            pSubmits=[struct('VkSubmitInfo', waitSemaphoreCount=0,
                             pWaitSemaphores=[], pWaitDstStageMask=[],
                             commandBufferCount=1,
                             pCommandBuffers=[cbs[16]],
                             signalSemaphoreCount=0,
                             pSignalSemaphores=[])],
            fence=P['fen'])
        # §7b exception contract: the rejected submit completes the
        # fence it carried — status is DEVICE_LOST, not NOT_READY
        cmd('vkGetFenceStatus', device=P['dev'], fence=P['fen'])
        for i in range(16):
            cmd('vkFreeCommandBuffers', device=P['dev'],
                commandPool=P['cp'], commandBufferCount=1,
                pCommandBuffers=[cbs[i]])
        cmd('vkAllocateCommandBuffers', device=P['dev'],
            pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                                 commandPool=P['cp'], level=0,
                                 commandBufferCount=1),
            pCommandBuffers=[cbs[16]])
        cmd('vkFreeCommandBuffers', device=P['dev'],
            commandPool=P['cp'], commandBufferCount=1,
            pCommandBuffers=[cbs[16]])
        cmd('vkDestroyCommandPool', device=P['dev'],
            commandPool=P['cp'])
        cmd('vkDestroyFence', device=P['dev'], fence=P['fen'])
        cmd('vkDestroyDevice', device=P['dev'])
        cmd('vkDestroyInstance', instance=P['inst'])
        return cmds, fm

    if kind == 'qry':
        # vkGetQueryPoolResults (ctype 49) directed arm.  The pool's
        # qslots stay unpublished on this host-only path, so every
        # read reports unavailable: a plain 64-bit GET replies
        # VK_NOT_READY with a zeroed REXBUF record payload, and a
        # WITH_AVAILABILITY variant adds the u64 availability words.
        Q = {k: newid() for k in ('qp',)}
        cmd('vkCreateInstance', pInstance=I['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=I['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[I['pd']])
        cmd('vkCreateDevice', physicalDevice=I['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=I['dev'])
        cmd('vkCreateQueryPool', device=I['dev'],
            pCreateInfo=struct('VkQueryPoolCreateInfo', flags=0,
                               queryType=0, queryCount=4,
                               pipelineStatistics=0),
            pQueryPool=Q['qp'])
        # flags=0x1 (64_BIT only): record = one u64 per query
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=4, flags=0x1, dataSize=32,
            stride=0, pData=bytes(32))
        # flags=0x9 (64_BIT|WITH_AVAILABILITY): record = u64 value +
        # u64 availability per query
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=4, flags=0x9, dataSize=64,
            stride=0, pData=bytes(64))
        # validation arms (refuse before the slot walk, so unpublished
        # slots are irrelevant): flags=0x5 sets 64_BIT plus the
        # unsupported PARTIAL bit -> FEATURE_NOT_PRESENT via the mask;
        # flags=0x0 clears the mandatory 64_BIT -> FEATURE_NOT_PRESENT
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=4, flags=0x5, dataSize=64,
            stride=0, pData=bytes(64))
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=4, flags=0x0, dataSize=32,
            stride=0, pData=bytes(32))
        cmd('vkDestroyQueryPool', device=I['dev'], queryPool=Q['qp'])
        cmd('vkDestroyDevice', device=I['dev'])
        cmd('vkDestroyInstance', instance=I['inst'])
        return cmds, fm

    if kind == 'qry2':
        # vkGetQueryPoolResults populated-slot arm.  A submitted command
        # buffer's query ops stamp e['qslots'] through _qry_op_apply
        # (mirroring cmdexec's StQry* ObjPay commit), so these GETs read
        # real availability + counter data — the 'qry' session covers
        # the all-unpublished NOT_READY path.
        Q = {k: newid() for k in ('qp', 'qo', 'qs')}
        cmd('vkCreateInstance', pInstance=I['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=I['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[I['pd']])
        cmd('vkCreateDevice', physicalDevice=I['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=I['dev'])
        cmd('vkGetDeviceQueue', device=I['dev'], queueFamilyIndex=0,
            queueIndex=0, pQueue=I['queue'])
        # timestamp pool (type 2): WriteTimestamp stamps avail + the
        # honest-0 counter; queries 2,3 stay unpublished
        cmd('vkCreateQueryPool', device=I['dev'],
            pCreateInfo=struct('VkQueryPoolCreateInfo', flags=0,
                               queryType=2, queryCount=4,
                               pipelineStatistics=0),
            pQueryPool=Q['qp'])
        # occlusion pool (type 0): Begin+End commits a zero count
        cmd('vkCreateQueryPool', device=I['dev'],
            pCreateInfo=struct('VkQueryPoolCreateInfo', flags=0,
                               queryType=0, queryCount=2,
                               pipelineStatistics=0),
            pQueryPool=Q['qo'])
        # statistics pool (type 1): mask 0x87 enables the four
        # bounded counters {0,1,2,7} -> one u64 per counter per query
        cmd('vkCreateQueryPool', device=I['dev'],
            pCreateInfo=struct('VkQueryPoolCreateInfo', flags=0,
                               queryType=1, queryCount=2,
                               pipelineStatistics=0x87),
            pQueryPool=Q['qs'])
        cmd('vkCreateCommandPool', device=I['dev'],
            pCreateInfo=struct('VkCommandPoolCreateInfo',
                               queueFamilyIndex=0),
            pCommandPool=I['cp'])
        cmd('vkAllocateCommandBuffers', device=I['dev'],
            pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                                 commandPool=I['cp'], level=0,
                                 commandBufferCount=1),
            pCommandBuffers=[I['cb']])
        cmd('vkBeginCommandBuffer', commandBuffer=I['cb'],
            pBeginInfo=struct('VkCommandBufferBeginInfo', flags=0,
                              pInheritanceInfo=None))
        cmd('vkCmdWriteTimestamp', commandBuffer=I['cb'],
            pipelineStage=0, queryPool=Q['qp'], query=0)
        cmd('vkCmdWriteTimestamp', commandBuffer=I['cb'],
            pipelineStage=0, queryPool=Q['qp'], query=1)
        cmd('vkCmdBeginQuery', commandBuffer=I['cb'],
            queryPool=Q['qo'], query=0, flags=0)
        cmd('vkCmdEndQuery', commandBuffer=I['cb'],
            queryPool=Q['qo'], query=0)
        cmd('vkCmdBeginQuery', commandBuffer=I['cb'],
            queryPool=Q['qs'], query=0, flags=0)
        cmd('vkCmdEndQuery', commandBuffer=I['cb'],
            queryPool=Q['qs'], query=0)
        cmd('vkEndCommandBuffer', commandBuffer=I['cb'])
        cmd('vkCreateFence', device=I['dev'],
            pCreateInfo=struct('VkFenceCreateInfo', flags=0),
            pFence=I['fen'])
        cmd('vkQueueSubmit', queue=I['queue'], submitCount=1,
            pSubmits=[struct('VkSubmitInfo', waitSemaphoreCount=0,
                             pWaitSemaphores=[], pWaitDstStageMask=[],
                             commandBufferCount=1,
                             pCommandBuffers=[I['cb']],
                             signalSemaphoreCount=0,
                             pSignalSemaphores=[])],
            fence=I['fen'])
        cmd('vkDeviceWaitIdle', device=I['dev'])
        # populated range (slots 0,1 stamped) -> VK_OK, one u64 each
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=2, flags=0x1, dataSize=16,
            stride=0, pData=bytes(16))
        # WITH_AVAILABILITY adds the u64 availability words
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=2, flags=0x9, dataSize=32,
            stride=0, pData=bytes(32))
        # WAIT (0x2) on already-available slots returns VK_OK without
        # blocking — exercises the admit mask + the StQryEnd re-poll
        # condition being evaluated and correctly not taken
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=2, flags=0x3, dataSize=16,
            stride=0, pData=bytes(16))
        # mixed range: slots 2,3 unpublished -> NOT_READY while the
        # per-query availability still distinguishes the stamped slots
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qp'],
            firstQuery=0, queryCount=4, flags=0x9, dataSize=64,
            stride=0, pData=bytes(64))
        # occlusion Begin/End committed an available zero count
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qo'],
            firstQuery=0, queryCount=1, flags=0x9, dataSize=16,
            stride=0, pData=bytes(16))
        # statistics pool: four enabled counters -> four u64 per query
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qs'],
            firstQuery=0, queryCount=1, flags=0x1, dataSize=32,
            stride=0, pData=bytes(32))
        # WITH_AVAILABILITY appends the u64 availability word
        cmd('vkGetQueryPoolResults', device=I['dev'], queryPool=Q['qs'],
            firstQuery=0, queryCount=1, flags=0x9, dataSize=40,
            stride=0, pData=bytes(40))
        cmd('vkDestroyQueryPool', device=I['dev'], queryPool=Q['qp'])
        cmd('vkDestroyQueryPool', device=I['dev'], queryPool=Q['qo'])
        cmd('vkDestroyQueryPool', device=I['dev'], queryPool=Q['qs'])
        cmd('vkFreeCommandBuffers', device=I['dev'],
            commandPool=I['cp'], commandBufferCount=1,
            pCommandBuffers=[I['cb']])
        cmd('vkDestroyCommandPool', device=I['dev'],
            commandPool=I['cp'])
        cmd('vkDestroyFence', device=I['dev'], fence=I['fen'])
        cmd('vkDestroyDevice', device=I['dev'])
        cmd('vkDestroyInstance', instance=I['inst'])
        return cmds, fm

    # ---------------- positive session ------------------------------------
    cmd('vkCreateInstance', pInstance=I['inst'])
    cmd('vkEnumeratePhysicalDevices', instance=I['inst'],
        pPhysicalDeviceCount=1, pPhysicalDevices=[I['pd']])
    cmd('vkGetPhysicalDeviceProperties', physicalDevice=I['pd'],
        pProperties=struct('VkPhysicalDeviceProperties'))
    cmd('vkGetPhysicalDeviceProperties2', physicalDevice=I['pd'],
        pProperties=struct('VkPhysicalDeviceProperties2',
                           pNext=[struct('VkPhysicalDeviceSubgroup'
                                         'Properties')]))
    cmd('vkGetPhysicalDeviceFeatures2', physicalDevice=I['pd'],
        pFeatures=struct('VkPhysicalDeviceFeatures2',
                         pNext=[struct('VkPhysicalDeviceMultiview'
                                       'Features')]))
    cmd('vkGetPhysicalDeviceMemoryProperties2', physicalDevice=I['pd'],
        pMemoryProperties=struct('VkPhysicalDeviceMemoryProperties2'))
    cmd('vkEnumerateDeviceExtensionProperties', physicalDevice=I['pd'],
        pLayerName=None, pPropertyCount=0, pProperties=[])
    cmd('vkCreateDevice', physicalDevice=I['pd'],
        pCreateInfo=struct(
            'VkDeviceCreateInfo',
            queueCreateInfoCount=1,
            pQueueCreateInfos=[struct(
                'VkDeviceQueueCreateInfo', queueFamilyIndex=0,
                queueCount=1, pQueuePriorities=[0x3F800000])],
            pEnabledFeatures=None,
            enabledExtensionCount=0, ppEnabledExtensionNames=[],
            enabledLayerCount=0, ppEnabledLayerNames=[]),
        pDevice=I['dev'])
    cmd('vkGetDeviceQueue', device=I['dev'], queueFamilyIndex=0,
        queueIndex=0, pQueue=I['queue'])
    cmd('vkAllocateMemory', device=I['dev'],
        pAllocateInfo=struct('VkMemoryAllocateInfo',
                             allocationSize=0x40000,
                             memoryTypeIndex=1, pNext=[]),
        pMemory=I['mem'])
    cmd('vkCreateBuffer', device=I['dev'],
        pCreateInfo=struct('VkBufferCreateInfo', size=4096,
                           usage=0x60 | 0x01, sharingMode=0,
                           queueFamilyIndexCount=0,
                           pQueueFamilyIndices=[]),
        pBuffer=I['buf'])
    cmd('vkGetBufferMemoryRequirements', device=I['dev'], buffer=I['buf'],
        pMemoryRequirements=struct('VkMemoryRequirements'))
    cmd('vkBindBufferMemory', device=I['dev'], buffer=I['buf'],
        memory=I['mem'], memoryOffset=0)
    cmd('vkCreateImage', device=I['dev'],
        pCreateInfo=struct('VkImageCreateInfo', imageType=1,   # 2D
                           format=37,     # R8G8B8A8_UNORM
                           extent=struct('VkExtent3D', width=64,
                                         height=64, depth=1),
                           mipLevels=1, arrayLayers=1, samples=1,
                           tiling=0, usage=0x02 | 0x08,
                           sharingMode=0, queueFamilyIndexCount=0,
                           pQueueFamilyIndices=[], initialLayout=0),
        pImage=I['img'])
    cmd('vkGetImageMemoryRequirements', device=I['dev'], image=I['img'],
        pMemoryRequirements=struct('VkMemoryRequirements'))
    cmd('vkBindImageMemory', device=I['dev'], image=I['img'],
        memory=I['mem'], memoryOffset=0x10000)
    cmd('vkCreateShaderModule', device=I['dev'],
        pCreateInfo=struct('VkShaderModuleCreateInfo',
                           codeSize=SPV_SESSION_B,
                           pCode=SPV_SESSION),
        pShaderModule=I['sm'])
    cmd('vkCreateDescriptorSetLayout', device=I['dev'],
        pCreateInfo=struct(
            'VkDescriptorSetLayoutCreateInfo', bindingCount=3,
            pBindings=[struct(
                'VkDescriptorSetLayoutBinding', binding=0,
                descriptorType=7,     # STORAGE_BUFFER
                descriptorCount=1, stageFlags=0x20,
                pImmutableSamplers=[]),
                struct(
                'VkDescriptorSetLayoutBinding', binding=1,
                descriptorType=6,     # UNIFORM_BUFFER, count>1
                descriptorCount=2, stageFlags=0x20,
                pImmutableSamplers=[]),
                struct(
                'VkDescriptorSetLayoutBinding', binding=2,
                descriptorType=1,     # COMBINED_IMAGE_SAMPLER (unsup)
                descriptorCount=1, stageFlags=0x20,
                pImmutableSamplers=[])]),
        pSetLayout=I['dsl'])
    cmd('vkCreatePipelineLayout', device=I['dev'],
        pCreateInfo=struct('VkPipelineLayoutCreateInfo',
                           setLayoutCount=1, pSetLayouts=[I['dsl']],
                           pushConstantRangeCount=1,
                           pPushConstantRanges=[struct(
                               'VkPushConstantRange', stageFlags=0x20,
                               offset=0, size=16)]),
        pPipelineLayout=I['pl'])
    cmd('vkCreateComputePipelines', device=I['dev'], pipelineCache=0,
        createInfoCount=1,
        pCreateInfos=[struct(
            'VkComputePipelineCreateInfo',
            stage=struct('VkPipelineShaderStageCreateInfo',
                         stage=0x20, module=I['sm'], pName='main',
                         pSpecializationInfo=None),
            layout=I['pl'], basePipelineHandle=0,
            basePipelineIndex=0)],
        pPipelines=[I['pipe']])
    cmd('vkCreateDescriptorPool', device=I['dev'],
        pCreateInfo=struct('VkDescriptorPoolCreateInfo', maxSets=2,
                           poolSizeCount=1,
                           pPoolSizes=[struct('VkDescriptorPoolSize',
                                              type=7,
                                              descriptorCount=3)]),
        pDescriptorPool=I['dp'])
    cmd('vkAllocateDescriptorSets', device=I['dev'],
        pAllocateInfo=struct('VkDescriptorSetAllocateInfo',
                             descriptorPool=I['dp'],
                             descriptorSetCount=2,
                             pSetLayouts=[I['dsl'], I['dsl']]),
        pDescriptorSets=[I['ds'], I['ds2']])
    cmd('vkUpdateDescriptorSets', device=I['dev'],
        descriptorWriteCount=2,
        pDescriptorWrites=[struct(
            'VkWriteDescriptorSet', dstSet=I['ds'], dstBinding=0,
            dstArrayElement=0, descriptorCount=1, descriptorType=7,
            pImageInfo=[], pTexelBufferView=[],
            pBufferInfo=[struct('VkDescriptorBufferInfo',
                                buffer=I['buf'], offset=0,
                                range=4096)]),
            struct(
            'VkWriteDescriptorSet', dstSet=I['ds2'], dstBinding=0,
            dstArrayElement=0, descriptorCount=1, descriptorType=6,
            pImageInfo=[], pTexelBufferView=[],
            pBufferInfo=[struct('VkDescriptorBufferInfo',
                                buffer=I['buf'], offset=256,
                                range=128)])],
        descriptorCopyCount=0, pDescriptorCopies=[])
    cmd('vkCreateCommandPool', device=I['dev'],
        pCreateInfo=struct('VkCommandPoolCreateInfo',
                           queueFamilyIndex=0),
        pCommandPool=I['cp'])
    cmd('vkAllocateCommandBuffers', device=I['dev'],
        pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                             commandPool=I['cp'], level=0,
                             commandBufferCount=1),
        pCommandBuffers=[I['cb']])
    cmd('vkBeginCommandBuffer', commandBuffer=I['cb'],
        pBeginInfo=struct('VkCommandBufferBeginInfo', flags=0,
                          pInheritanceInfo=None))
    cmd('vkCmdBindPipeline', commandBuffer=I['cb'],
        pipelineBindPoint=1, pipeline=I['pipe'])
    cmd('vkCmdBindDescriptorSets', commandBuffer=I['cb'],
        pipelineBindPoint=1, layout=I['pl'], firstSet=0,
        descriptorSetCount=2, pDescriptorSets=[I['ds'], I['ds2']],
        dynamicOffsetCount=1, pDynamicOffsets=[0x40])
    cmd('vkCmdPushConstants', commandBuffer=I['cb'], layout=I['pl'],
        stageFlags=0x20, offset=0, size=16,
        pValues=b'\x2a\x00\x00\x00\x2b\x00\x00\x00'
                b'\x2c\x00\x00\x00\x2d\x00\x00\x00')
    cmd('vkCmdDispatch', commandBuffer=I['cb'],
        groupCountX=1, groupCountY=1, groupCountZ=1)
    cmd('vkEndCommandBuffer', commandBuffer=I['cb'])
    cmd('vkCreateFence', device=I['dev'],
        pCreateInfo=struct('VkFenceCreateInfo', flags=0),
        pFence=I['fen'])
    cmd('vkQueueSubmit', queue=I['queue'], submitCount=1,
        pSubmits=[struct('VkSubmitInfo', waitSemaphoreCount=0,
                         pWaitSemaphores=[], pWaitDstStageMask=[],
                         commandBufferCount=1,
                         pCommandBuffers=[I['cb']],
                         signalSemaphoreCount=0,
                         pSignalSemaphores=[])],
        fence=I['fen'])
    cmd('vkDeviceWaitIdle', device=I['dev'])
    cmd('vkWaitForFences', device=I['dev'], fenceCount=1,
        pFences=[I['fen']], waitAll=1, timeout=0xFFFFFFFFFFFFFFFF)
    cmd('vkGetFenceStatus', device=I['dev'], fence=I['fen'])
    # destroys in reverse creation order
    cmd('vkDestroyFence', device=I['dev'], fence=I['fen'])
    cmd('vkFreeCommandBuffers', device=I['dev'], commandPool=I['cp'],
        commandBufferCount=1, pCommandBuffers=[I['cb']])
    cmd('vkDestroyCommandPool', device=I['dev'], commandPool=I['cp'])
    cmd('vkFreeDescriptorSets', device=I['dev'], descriptorPool=I['dp'],
        descriptorSetCount=2, pDescriptorSets=[I['ds'], I['ds2']])
    cmd('vkDestroyDescriptorPool', device=I['dev'],
        descriptorPool=I['dp'])
    cmd('vkDestroyPipeline', device=I['dev'], pipeline=I['pipe'])
    cmd('vkDestroyPipelineLayout', device=I['dev'],
        pipelineLayout=I['pl'])
    cmd('vkDestroyDescriptorSetLayout', device=I['dev'],
        descriptorSetLayout=I['dsl'])
    cmd('vkDestroyShaderModule', device=I['dev'], shaderModule=I['sm'])
    cmd('vkDestroyImage', device=I['dev'], image=I['img'])
    cmd('vkDestroyBuffer', device=I['dev'], buffer=I['buf'])
    cmd('vkFreeMemory', device=I['dev'], memory=I['mem'])
    cmd('vkDestroyDevice', device=I['dev'])
    cmd('vkDestroyInstance', instance=I['inst'])

    # ---------------- negative arm 1: vkCmd* before begin -------------------
    A = {k: newid() for k in ('inst', 'pd', 'dev', 'cp', 'cb')}
    cmd('vkCreateInstance', reset=True, pInstance=A['inst'])
    cmd('vkEnumeratePhysicalDevices', instance=A['inst'],
        pPhysicalDeviceCount=1, pPhysicalDevices=[A['pd']])
    cmd('vkCreateDevice', physicalDevice=A['pd'],
        pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=A['dev'])
    cmd('vkCreateCommandPool', device=A['dev'],
        pCreateInfo=struct('VkCommandPoolCreateInfo',
                           queueFamilyIndex=0),
        pCommandPool=A['cp'])
    cmd('vkAllocateCommandBuffers', device=A['dev'],
        pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                             commandPool=A['cp'], level=0,
                             commandBufferCount=1),
        pCommandBuffers=[A['cb']])
    cmd('vkCmdDispatch', commandBuffer=A['cb'],
        groupCountX=1, groupCountY=1, groupCountZ=1)
    cmd('vkFreeCommandBuffers', device=A['dev'], commandPool=A['cp'],
        commandBufferCount=1, pCommandBuffers=[A['cb']])
    cmd('vkDestroyCommandPool', device=A['dev'], commandPool=A['cp'])
    cmd('vkDestroyDevice', device=A['dev'])
    cmd('vkDestroyInstance', instance=A['inst'])

    # ---------------- negative arm 2: submit of unsealed buffer -------------
    B = {k: newid() for k in ('inst', 'pd', 'dev', 'queue', 'cp', 'cb')}
    cmd('vkCreateInstance', reset=True, pInstance=B['inst'])
    cmd('vkEnumeratePhysicalDevices', instance=B['inst'],
        pPhysicalDeviceCount=1, pPhysicalDevices=[B['pd']])
    cmd('vkCreateDevice', physicalDevice=B['pd'],
        pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=B['dev'])
    cmd('vkGetDeviceQueue', device=B['dev'], queueFamilyIndex=0,
        queueIndex=0, pQueue=B['queue'])
    cmd('vkCreateCommandPool', device=B['dev'],
        pCreateInfo=struct('VkCommandPoolCreateInfo',
                           queueFamilyIndex=0),
        pCommandPool=B['cp'])
    cmd('vkAllocateCommandBuffers', device=B['dev'],
        pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                             commandPool=B['cp'], level=0,
                             commandBufferCount=1),
        pCommandBuffers=[B['cb']])
    cmd('vkBeginCommandBuffer', commandBuffer=B['cb'],
        pBeginInfo=struct('VkCommandBufferBeginInfo', flags=0,
                          pInheritanceInfo=None))
    cmd('vkQueueSubmit', queue=B['queue'], submitCount=1,
        pSubmits=[struct('VkSubmitInfo', waitSemaphoreCount=0,
                         pWaitSemaphores=[], pWaitDstStageMask=[],
                         commandBufferCount=1,
                         pCommandBuffers=[B['cb']],
                         signalSemaphoreCount=0,
                         pSignalSemaphores=[])],
        fence=0)
    cmd('vkFreeCommandBuffers', device=B['dev'], commandPool=B['cp'],
        commandBufferCount=1, pCommandBuffers=[B['cb']])
    cmd('vkDestroyCommandPool', device=B['dev'], commandPool=B['cp'])
    cmd('vkDestroyDevice', device=B['dev'])
    cmd('vkDestroyInstance', instance=B['inst'])

    # --------------- negative arm 3: destroy of pinned buffer ---------------
    # §7b/5a-ii: a dispatch only reaches the work port when a live
    # pipeline is bound, so the arm creates its own module+pipeline;
    # the gated work port then keeps the submission pinned
    C = {k: newid() for k in ('inst', 'pd', 'dev', 'queue', 'sm', 'pl',
                              'pipe', 'cp', 'cb')}
    cmd('vkCreateInstance', reset=True, pInstance=C['inst'])
    cmd('vkEnumeratePhysicalDevices', instance=C['inst'],
        pPhysicalDeviceCount=1, pPhysicalDevices=[C['pd']])
    cmd('vkCreateDevice', physicalDevice=C['pd'],
        pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=C['dev'])
    cmd('vkGetDeviceQueue', device=C['dev'], queueFamilyIndex=0,
        queueIndex=0, pQueue=C['queue'])
    cmd('vkCreateShaderModule', device=C['dev'],
        pCreateInfo=struct('VkShaderModuleCreateInfo',
                           codeSize=SPV_SESSION_B,
                           pCode=SPV_SESSION),
        pShaderModule=C['sm'])
    cmd('vkCreatePipelineLayout', device=C['dev'],
        pCreateInfo=struct('VkPipelineLayoutCreateInfo',
                           setLayoutCount=0, pSetLayouts=[],
                           pushConstantRangeCount=0,
                           pPushConstantRanges=[]),
        pPipelineLayout=C['pl'])
    cmd('vkCreateComputePipelines', device=C['dev'], pipelineCache=0,
        createInfoCount=1,
        pCreateInfos=[struct(
            'VkComputePipelineCreateInfo',
            stage=struct('VkPipelineShaderStageCreateInfo',
                         stage=0x20, module=C['sm'], pName='main',
                         pSpecializationInfo=None),
            layout=C['pl'], basePipelineHandle=0,
            basePipelineIndex=0)],
        pPipelines=[C['pipe']])
    cmd('vkCreateCommandPool', device=C['dev'],
        pCreateInfo=struct('VkCommandPoolCreateInfo',
                           queueFamilyIndex=0),
        pCommandPool=C['cp'])
    cmd('vkAllocateCommandBuffers', device=C['dev'],
        pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                             commandPool=C['cp'], level=0,
                             commandBufferCount=1),
        pCommandBuffers=[C['cb']])
    cmd('vkBeginCommandBuffer', commandBuffer=C['cb'],
        pBeginInfo=struct('VkCommandBufferBeginInfo', flags=0,
                          pInheritanceInfo=None))
    cmd('vkCmdBindPipeline', commandBuffer=C['cb'],
        pipelineBindPoint=1, pipeline=C['pipe'])
    cmd('vkCmdDispatch', commandBuffer=C['cb'],
        groupCountX=1, groupCountY=1, groupCountZ=1)
    cmd('vkEndCommandBuffer', commandBuffer=C['cb'])
    cmd('vkQueueSubmit', queue=C['queue'], submitCount=1,
        pSubmits=[struct('VkSubmitInfo', waitSemaphoreCount=0,
                         pWaitSemaphores=[], pWaitDstStageMask=[],
                         commandBufferCount=1,
                         pCommandBuffers=[C['cb']],
                         signalSemaphoreCount=0,
                         pSignalSemaphores=[])],
        fence=0)
    cmd('vkFreeCommandBuffers', device=C['dev'], commandPool=C['cp'],
        commandBufferCount=1, pCommandBuffers=[C['cb']])
    # wait for execution, then the retire succeeds
    cmd('vkDeviceWaitIdle', device=C['dev'])
    cmd('vkFreeCommandBuffers', device=C['dev'], commandPool=C['cp'],
        commandBufferCount=1, pCommandBuffers=[C['cb']])
    cmd('vkDestroyPipeline', device=C['dev'], pipeline=C['pipe'])
    cmd('vkDestroyPipelineLayout', device=C['dev'],
        pipelineLayout=C['pl'])
    cmd('vkDestroyShaderModule', device=C['dev'], shaderModule=C['sm'])
    cmd('vkDestroyCommandPool', device=C['dev'], commandPool=C['cp'])
    cmd('vkDestroyDevice', device=C['dev'])
    cmd('vkDestroyInstance', instance=C['inst'])

    # ------------- negative arm 4: destroy device with children -------------
    D = {k: newid() for k in ('inst', 'pd', 'dev', 'buf')}
    cmd('vkCreateInstance', reset=True, pInstance=D['inst'])
    cmd('vkEnumeratePhysicalDevices', instance=D['inst'],
        pPhysicalDeviceCount=1, pPhysicalDevices=[D['pd']])
    cmd('vkCreateDevice', physicalDevice=D['pd'],
        pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=D['dev'])
    cmd('vkCreateBuffer', device=D['dev'],
        pCreateInfo=struct('VkBufferCreateInfo', size=256,
                           usage=0x01, sharingMode=0,
                           queueFamilyIndexCount=0,
                           pQueueFamilyIndices=[]),
        pBuffer=D['buf'])
    cmd('vkDestroyDevice', device=D['dev'])
    cmd('vkDestroyBuffer', device=D['dev'], buffer=D['buf'])
    cmd('vkDestroyDevice', device=D['dev'])
    cmd('vkDestroyInstance', instance=D['inst'])

    # ------------- negative arm 5: stale handle after destroy ---------------
    E = {k: newid() for k in ('inst', 'pd', 'dev', 'buf')}
    cmd('vkCreateInstance', reset=True, pInstance=E['inst'])
    cmd('vkEnumeratePhysicalDevices', instance=E['inst'],
        pPhysicalDeviceCount=1, pPhysicalDevices=[E['pd']])
    cmd('vkCreateDevice', physicalDevice=E['pd'],
        pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=E['dev'])
    cmd('vkCreateBuffer', device=E['dev'],
        pCreateInfo=struct('VkBufferCreateInfo', size=256,
                           usage=0x01, sharingMode=0,
                           queueFamilyIndexCount=0,
                           pQueueFamilyIndices=[]),
        pBuffer=E['buf'])
    cmd('vkDestroyBuffer', device=E['dev'], buffer=E['buf'])
    cmd('vkGetBufferMemoryRequirements', device=E['dev'], buffer=E['buf'],
        pMemoryRequirements=struct('VkMemoryRequirements'))
    cmd('vkDestroyDevice', device=E['dev'])
    cmd('vkDestroyInstance', instance=E['inst'])

    # ---- §7b helpers for the descriptor/payload arms --------------------
    def dev_prefix(P):
        cmd('vkCreateInstance', reset=True, pInstance=P['inst'])
        cmd('vkEnumeratePhysicalDevices', instance=P['inst'],
            pPhysicalDeviceCount=1, pPhysicalDevices=[P['pd']])
        cmd('vkCreateDevice', physicalDevice=P['pd'],
            pCreateInfo=struct('VkDeviceCreateInfo'), pDevice=P['dev'])

    def dset_prefix(P):
        dev_prefix(P)
        cmd('vkCreateBuffer', device=P['dev'],
            pCreateInfo=struct('VkBufferCreateInfo', size=256,
                               usage=0x60 | 0x01, sharingMode=0,
                               queueFamilyIndexCount=0,
                               pQueueFamilyIndices=[]),
            pBuffer=P['buf'])
        cmd('vkCreateDescriptorSetLayout', device=P['dev'],
            pCreateInfo=struct(
                'VkDescriptorSetLayoutCreateInfo', bindingCount=1,
                pBindings=[struct('VkDescriptorSetLayoutBinding',
                                  binding=0, descriptorType=7,
                                  descriptorCount=1, stageFlags=0x20,
                                  pImmutableSamplers=[])]),
            pSetLayout=P['dsl'])
        cmd('vkCreateDescriptorPool', device=P['dev'],
            pCreateInfo=struct('VkDescriptorPoolCreateInfo', maxSets=1,
                               poolSizeCount=1,
                               pPoolSizes=[struct(
                                   'VkDescriptorPoolSize', type=7,
                                   descriptorCount=1)]),
            pDescriptorPool=P['dp'])
        cmd('vkAllocateDescriptorSets', device=P['dev'],
            pAllocateInfo=struct('VkDescriptorSetAllocateInfo',
                                 descriptorPool=P['dp'],
                                 descriptorSetCount=1,
                                 pSetLayouts=[P['dsl']]),
            pDescriptorSets=[P['ds']])

    def dset_teardown(P, destroy_buf=True):
        cmd('vkFreeDescriptorSets', device=P['dev'],
            descriptorPool=P['dp'], descriptorSetCount=1,
            pDescriptorSets=[P['ds']])
        cmd('vkDestroyDescriptorPool', device=P['dev'],
            descriptorPool=P['dp'])
        cmd('vkDestroyDescriptorSetLayout', device=P['dev'],
            descriptorSetLayout=P['dsl'])
        if destroy_buf:
            cmd('vkDestroyBuffer', device=P['dev'], buffer=P['buf'])
        cmd('vkDestroyDevice', device=P['dev'])
        cmd('vkDestroyInstance', instance=P['inst'])

    # ------- arm 6: update to a destroyed buffer -> unsupported entry ----
    F = {k: newid() for k in ('inst', 'pd', 'dev', 'buf', 'dsl', 'dp',
                              'ds')}
    dset_prefix(F)
    cmd('vkDestroyBuffer', device=F['dev'], buffer=F['buf'])
    cmd('vkUpdateDescriptorSets', device=F['dev'],
        descriptorWriteCount=1,
        pDescriptorWrites=[struct(
            'VkWriteDescriptorSet', dstSet=F['ds'], dstBinding=0,
            dstArrayElement=0, descriptorCount=1, descriptorType=7,
            pImageInfo=[], pTexelBufferView=[],
            pBufferInfo=[struct('VkDescriptorBufferInfo',
                                buffer=F['buf'], offset=0,
                                range=256)])],
        descriptorCopyCount=0, pDescriptorCopies=[])
    dset_teardown(F, destroy_buf=False)

    # ------- arm 7: dstBinding >= nbind -> unsupported entry -------------
    G7 = {k: newid() for k in ('inst', 'pd', 'dev', 'buf', 'dsl', 'dp',
                               'ds')}
    dset_prefix(G7)
    cmd('vkUpdateDescriptorSets', device=G7['dev'],
        descriptorWriteCount=1,
        pDescriptorWrites=[struct(
            'VkWriteDescriptorSet', dstSet=G7['ds'], dstBinding=5,
            dstArrayElement=0, descriptorCount=1, descriptorType=7,
            pImageInfo=[], pTexelBufferView=[],
            pBufferInfo=[struct('VkDescriptorBufferInfo',
                                buffer=G7['buf'], offset=0,
                                range=256)])],
        descriptorCopyCount=0, pDescriptorCopies=[])
    dset_teardown(G7)

    # ------- arm 8: pValues over 256 B -> UNKNOWN + INVALID --------------
    H = {k: newid() for k in ('inst', 'pd', 'dev', 'pl', 'cp', 'cb')}
    dev_prefix(H)
    cmd('vkCreatePipelineLayout', device=H['dev'],
        pCreateInfo=struct('VkPipelineLayoutCreateInfo',
                           setLayoutCount=0, pSetLayouts=[],
                           pushConstantRangeCount=0,
                           pPushConstantRanges=[]),
        pPipelineLayout=H['pl'])
    cmd('vkCreateCommandPool', device=H['dev'],
        pCreateInfo=struct('VkCommandPoolCreateInfo',
                           queueFamilyIndex=0),
        pCommandPool=H['cp'])
    cmd('vkAllocateCommandBuffers', device=H['dev'],
        pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                             commandPool=H['cp'], level=0,
                             commandBufferCount=1),
        pCommandBuffers=[H['cb']])
    cmd('vkBeginCommandBuffer', commandBuffer=H['cb'],
        pBeginInfo=struct('VkCommandBufferBeginInfo', flags=0,
                          pInheritanceInfo=None))
    cmd('vkCmdPushConstants', commandBuffer=H['cb'], layout=H['pl'],
        stageFlags=0x20, offset=0, size=260, pValues=b'\x01' * 256)
    cmd('vkCmdDispatch', commandBuffer=H['cb'],
        groupCountX=1, groupCountY=1, groupCountZ=1)
    cmd('vkFreeCommandBuffers', device=H['dev'], commandPool=H['cp'],
        commandBufferCount=1, pCommandBuffers=[H['cb']])
    cmd('vkDestroyCommandPool', device=H['dev'], commandPool=H['cp'])
    cmd('vkDestroyPipelineLayout', device=H['dev'],
        pipelineLayout=H['pl'])
    cmd('vkDestroyDevice', device=H['dev'])
    cmd('vkDestroyInstance', instance=H['inst'])

    # ------- arm 9: descriptor update wider than the old 1024-word ------
    # stage.  PayStageWords is 32768, so 3 writes x 64 buffer infos
    # (1167 words) must be accepted and walked, not faulted.  A KEEP
    # stream past 32768 is still APU_VN_FAULT_PAYLOAD.
    J = {k: newid() for k in ('inst', 'pd', 'dev', 'ds', 'buf')}
    dev_prefix(J)
    cmd('vkUpdateDescriptorSets', device=J['dev'],
        descriptorWriteCount=3,
        pDescriptorWrites=[struct(
            'VkWriteDescriptorSet', dstSet=J['ds'], dstBinding=i,
            dstArrayElement=0, descriptorCount=64, descriptorType=7,
            pImageInfo=[], pTexelBufferView=[],
            pBufferInfo=[struct('VkDescriptorBufferInfo',
                                buffer=J['buf'], offset=4 * k,
                                range=16)
                         for k in range(64)])
            for i in range(3)],
        descriptorCopyCount=0, pDescriptorCopies=[])
    cmd('vkDestroyDevice', device=J['dev'])
    cmd('vkDestroyInstance', instance=J['inst'])

    # ------- arm 10: cmdrec payload arena overflow -> PAY_FULL -----------
    K = {k: newid() for k in ('inst', 'pd', 'dev', 'pl', 'cp', 'cb')}
    dev_prefix(K)
    cmd('vkCreatePipelineLayout', device=K['dev'],
        pCreateInfo=struct('VkPipelineLayoutCreateInfo',
                           setLayoutCount=0, pSetLayouts=[],
                           pushConstantRangeCount=0,
                           pPushConstantRanges=[]),
        pPipelineLayout=K['pl'])
    cmd('vkCreateCommandPool', device=K['dev'],
        pCreateInfo=struct('VkCommandPoolCreateInfo',
                           queueFamilyIndex=0),
        pCommandPool=K['cp'])
    cmd('vkAllocateCommandBuffers', device=K['dev'],
        pAllocateInfo=struct('VkCommandBufferAllocateInfo',
                             commandPool=K['cp'], level=0,
                             commandBufferCount=1),
        pCommandBuffers=[K['cb']])
    cmd('vkBeginCommandBuffer', commandBuffer=K['cb'],
        pBeginInfo=struct('VkCommandBufferBeginInfo', flags=0,
                          pInheritanceInfo=None))
    # 34 staged words each ({offset,size,32 value words}); the 8th
    # append crosses the 256-word arena -> PAY_FULL + INVALID
    for _i in range(8):
        cmd('vkCmdPushConstants', commandBuffer=K['cb'], layout=K['pl'],
            stageFlags=0x20, offset=0, size=128,
            pValues=bytes([_i & 0xFF]) * 128)
    cmd('vkFreeCommandBuffers', device=K['dev'], commandPool=K['cp'],
        commandBufferCount=1, pCommandBuffers=[K['cb']])
    cmd('vkDestroyCommandPool', device=K['dev'], commandPool=K['cp'])
    cmd('vkDestroyPipelineLayout', device=K['dev'],
        pipelineLayout=K['pl'])
    cmd('vkDestroyDevice', device=K['dev'])
    cmd('vkDestroyInstance', instance=K['inst'])

    return cmds, fm


def write_session(name, cmds, fm):
    """Emit ue_sm5_session.hex/.exp and a Mesa-decode instance JSON."""
    hex_lines = []
    exp_lines = []
    base = 0
    insts = []
    for c in cmds:
        words = c['words']
        out = c['out']
        rec = c['rec']
        flags = (1 if out['rep'] else 0) | \
                (2 if out['record'] is not None else 0) | \
                (4 if out['work'] else 0) | (8 if c['reset'] else 0) | \
                (16 if out.get('gate') else 0) | \
                (32 if out.get('rep_wild') else 0)
        hex_lines.append('// %s' % c['name'])
        hex_lines += ['%08X' % w for w in words]
        rw = list(out['record'] and sess_rec_words(out['record'])
                  or [0] * 16)
        rep = list(out['rep'][:SESSION_MAX_REP])
        rep += [0] * (SESSION_MAX_REP - len(rep))
        work = list(out['work'][:8]) + [0] * (8 - len(out['work'][:8]))
        exp_lines.append('// %s' % c['name'])
        exp_lines += ['%08X' % base, '%08X' % len(words),
                      '%08X' % rec['type'], '%08X' % flags,
                      '%08X' % (out['result'] & 0xFFFFFFFF),
                      '%08X' % len(out['rep']),
                      '%08X' % c['live'], '%08X' % (out['fault'] & 0xF)]
        exp_lines += ['%08X' % w for w in rw]
        exp_lines += ['%08X' % len(out['work'])]
        exp_lines += ['%08X' % w for w in work]
        exp_lines += ['%08X' % len(out['rep'])]
        exp_lines += ['%08X' % w for w in rep]
        base += len(words)
        if out['rep']:
            insts.append({'cmd': c['name'], 'i': len(insts),
                          'targs': c['args'], 'rep': out['rep'],
                          'result': out['result'], 'ty': c['ty'],
                          'exec_w': []})
    exp_lines.append('// end')
    exp_lines += ['FFFFFFFF', 'FFFFFFFF']
    # §7b: ObjPay / cmdrec-arena write expectations, checked by the TB
    # after the indexed command completes.
    #   tag 1 {tag, rec, n, (addr, word)*n}      -- ObjPay contents
    #   tag 2 {tag, rec, cbuf, n, (idx, word)*n} -- arena contents
    #   tag 3 {tag, rec, n, (byteaddr, word)*n}  -- §12.3 F5 descriptor
    #           records in the TB aperture (shmem)
    pay_lines = []
    for i, c in enumerate(cmds):
        pw = c['out'].get('payw') or []
        aw = c['out'].get('arenaw') or []
        apw = c['out'].get('apw') or []
        if pw:
            pay_lines.append('// %s' % c['name'])
            pay_lines += ['%08X' % 1, '%08X' % i, '%08X' % len(pw)]
            for a, w in pw:
                pay_lines += ['%08X' % a, '%08X' % w]
        if aw:
            pay_lines.append('// %s arena' % c['name'])
            pay_lines += ['%08X' % 2, '%08X' % i, '%08X' % aw[0][0],
                          '%08X' % len(aw)]
            for _b, a, w in aw:
                pay_lines += ['%08X' % a, '%08X' % w]
        if apw:
            pay_lines.append('// %s aperture' % c['name'])
            pay_lines += ['%08X' % 3, '%08X' % i, '%08X' % len(apw)]
            for a, w in apw:
                pay_lines += ['%08X' % a, '%08X' % w]
    pay_lines.append('// end')
    pay_lines.append('FFFFFFFF')
    (VEC_DIR / (name + '.hex')).write_text(
        '\n'.join(hex_lines) + '\n', encoding='utf-8')
    (VEC_DIR / (name + '.exp')).write_text(
        '\n'.join(exp_lines) + '\n', encoding='utf-8')
    (VEC_DIR / (name + '.pay')).write_text(
        '\n'.join(pay_lines) + '\n', encoding='utf-8')
    import json as _json
    (VEC_DIR / (name + '.json')).write_text(
        _json.dumps([{'cmd': i['cmd'], 'i': i['i'],
                      'targs': to_jsonable(i['targs']),
                      'rep': i['rep'], 'result': i['result']}
                     for i in insts]), encoding='utf-8')
    return insts


# ---------------------------------------------------------------------------
# §6b transport: virtio-gpu control queue + Venus ring guest-script vectors
# ---------------------------------------------------------------------------

# virtio-gpu UAPI ids (pinned Resolute linux/virtio_gpu.h);
# 0x0107 is RESOURCE_DETACH_BACKING — the capset commands are 0x0108/0x0109.
VG_GET_CAPSET_INFO   = 0x0108
VG_GET_CAPSET        = 0x0109
VG_RESOURCE_UNREF    = 0x0102
VG_RESOURCE_CREATE_BLOB = 0x010C
VG_CTX_CREATE        = 0x0200
VG_CTX_DESTROY       = 0x0201
VG_CTX_ATTACH        = 0x0202
VG_CTX_DETACH        = 0x0203
VG_SUBMIT_3D         = 0x0207
VG_MAP_BLOB          = 0x0208
VG_UNMAP_BLOB        = 0x0209
VG_RESP_NODATA       = 0x1100
VG_RESP_CAPSET_INFO  = 0x1102
VG_RESP_CAPSET       = 0x1103
VG_RESP_MAP_INFO     = 0x1106
VG_ERR_UNSPEC        = 0x1200
VG_ERR_OOM           = 0x1201   # §12.3 3d-d: relocation eviction failed
VG_ERR_RESOURCE      = 0x1203
VG_ERR_CTX           = 0x1204
VG_ERR_PARAM         = 0x1205
VG_FLAG_FENCE        = 0x01
VG_BLOB_HOST3D       = 0x02
VG_BLOB_MAPPABLE     = 0x01
# §12.3 3d-d: vgctl keeps a real ObjTab entry per virtio ctx and per
# blob resource (g6lc_apu_vgctl StOtReq, ids tagged with
# APU_VG_ID_TAG).  They consume slots, so the descriptor-record
# {gen,slot} handles can only line up if the model mirrors the
# ALLOC/RETIRE at the same tape position.  Blob entries live in the
# never-destroyed ctx 0 (attach/detach is access control, not
# ownership); the ctx entry is tagged with its own ctx so RESET_CTX
# sweeps it too.
VG_ID_TAG            = 0x0000_0001_0000_0000
# ctx entries tag into their own subspace (kernel ctx ids and blob
# rids come from separate dense allocators — same tag space DUPs;
# 0x0002 is APU_VN_ID_TAG, the client-object space)
VG_CTX_TAG           = 0x0000_0003_0000_0000

# Kind ids are vk.xml-ordered in the generated pkg and shift whenever a
# command-set addition introduces a new handle kind — parse them, do not
# hardcode.
def _pkg_kind(name):
    tag = 'APU_VN_KIND_%s' % name
    pkg = (REPO / 'corev_apu' / 'apu' / 'include'
           / 'g6lc_apu_vn_pkg.sv').read_text()
    for ln in pkg.splitlines():
        f = ln.split('//')[0].strip()
        if f.startswith(tag + ' '):
            return int(f.split('=')[1].strip().rstrip(','))
    raise AssertionError(tag + ' not in g6lc_apu_vn_pkg.sv')

VG_MAP_WC            = 0x03
VG_CAPSET_VENUS      = 4
# ring-table geometry must track g6lc_apu_vnpump Rings (default 64)
VN_RINGS             = 64


def _check_uapi():
    """Cross-check the VG_* opcode/response literals against the pinned
    kernel UAPI header (enum order is load-bearing — a mis-keyed
    constant once shipped CREATE_BLOB as ASSIGN_UUID's value)."""
    import re
    h = (REPO / 'g6lc_qemu' / 'linux-dist' / 'ubuntu' / 'kernel'
         / 'include' / 'uapi' / 'linux' / 'virtio_gpu.h').read_text()
    vals = {}
    cur = None
    for line in h.splitlines():
        m = re.match(r'\s*VIRTIO_GPU_(CMD|RESP)_(\w+)'
                     r'(?:\s*=\s*0x([0-9a-fA-F]+))?,\s*$', line)
        if not m:
            continue
        cur = int(m.group(3), 16) if m.group(3) else cur + 1
        vals['VIRTIO_GPU_%s_%s' % (m.group(1), m.group(2))] = cur
    want = {
        'CMD_GET_CAPSET_INFO': VG_GET_CAPSET_INFO,
        'CMD_GET_CAPSET': VG_GET_CAPSET,
        'CMD_RESOURCE_UNREF': VG_RESOURCE_UNREF,
        'CMD_RESOURCE_CREATE_BLOB': VG_RESOURCE_CREATE_BLOB,
        'CMD_CTX_CREATE': VG_CTX_CREATE,
        'CMD_CTX_DESTROY': VG_CTX_DESTROY,
        'CMD_CTX_ATTACH_RESOURCE': VG_CTX_ATTACH,
        'CMD_CTX_DETACH_RESOURCE': VG_CTX_DETACH,
        'CMD_SUBMIT_3D': VG_SUBMIT_3D,
        'CMD_RESOURCE_MAP_BLOB': VG_MAP_BLOB,
        'CMD_RESOURCE_UNMAP_BLOB': VG_UNMAP_BLOB,
        'RESP_OK_NODATA': VG_RESP_NODATA,
        'RESP_OK_CAPSET_INFO': VG_RESP_CAPSET_INFO,
        'RESP_OK_CAPSET': VG_RESP_CAPSET,
        'RESP_OK_MAP_INFO': VG_RESP_MAP_INFO,
        'RESP_ERR_UNSPEC': VG_ERR_UNSPEC,
        'RESP_ERR_INVALID_RESOURCE_ID': VG_ERR_RESOURCE,
        'RESP_ERR_INVALID_CONTEXT_ID': VG_ERR_CTX,
        'RESP_ERR_INVALID_PARAMETER': VG_ERR_PARAM,
    }
    for k, v in want.items():
        assert vals['VIRTIO_GPU_' + k] == v, \
            'UAPI mismatch: %s header=%#x model=%#x' % (
                k, vals['VIRTIO_GPU_' + k], v)


# tape opcodes (.hex): the TB replays this guest script
TP_END       = 0   # no operands
TP_MEMW      = 1   # [n][addr_lo][addr_hi][w0..]   write guest RAM words
TP_CHAIN     = 2   # [nd][per-desc: alo ahi len dflags]..[flags][flo][fhi][ctx][ridx]
TP_APW       = 3   # [n][ap_off_lo][ap_off_hi][w0..] write aperture words
TP_WAIT_HEAD = 4   # [ring][target_lo][target_hi][timeout]
TP_WAIT_IDLE = 5   # [ring][timeout]   poll ring.status for the IDLE bit
TP_CHECK     = 6   # [what][a0][a1]    consume .exp record(s) (a0,a1 = aux)
TP_DELAY     = 7   # [cycles]          idle the TB clock this long
TP_APGUARD   = 8   # [n][per-range: lo lo_hi sz]*n  arm the aperture-write
                   # allow-list: every device aperture write outside a
                   # listed {lo,size} range is fatal (n=0 = no writes at
                   # all).  §12.3 5b-r2 C ctx-kill session proof.
APGUARD_MAX  = 16

# CHECK 'what' selectors
CK_HEAD   = 0      # a0=ring
CK_STATUS = 1      # a0=ring
CK_REPLY  = 2      # a0=nwords, a1=aperture byte offset of reply window start
CK_LIVE   = 3
CK_EXTRA  = 4      # a0=ring, a1=extra region byte offset
CK_TAIL   = 5      # a0=ring  (guest-side tail store visible in aperture)
CK_APR    = 6      # a0=nwords, a1=aperture byte offset (Gate 1/2 readback)

# .exp record kinds (8 words each, sentinel FFFFFFFF FFFFFFFF)
EK_RESP   = 1      # {kind, used_len, resp_type, nbody, 0,0,0,0}
EK_BODY   = 2      # {kind, w0, w1, w2, w3, w4, w5, w6}   7 payload words
EK_HEAD   = 3      # {kind, ring, exp_head, 0,0,0,0,0}
EK_STATUS = 4      # {kind, ring, exp_status, 0,0,0,0,0}
EK_REPLY  = 5      # {kind, idx, exp_word, 0,0,0,0,0}
EK_LIVE   = 6      # {kind, exp_live, 0,0,0,0,0,0}
EK_EXTRA  = 7      # {kind, ring, byte_off, exp_word, 0,0,0,0}
EK_FENCE  = 8      # {kind, fence_lo, fence_hi, ring_idx, 0,0,0,0}
EK_TAIL   = 9      # {kind, ring, exp_tail, 0,0,0,0,0}
EK_APRCHK = 10     # {kind, byte_off, model_word, oracle_word, cls} — the
                   # §7a gates at vgtop: Gate 1 aperture==model bit-exact,
                   # Gate 2 aperture vs oracle (cls 0 int/bool exact,
                   # cls 1 float <= 2 ULP)
EK_PAGES  = 11     # {kind, exp_alloc_pages, 0,0,0,0,0} — allocated
                   # aperture pages at a CK_LIVE point (blobs persist;
                   # device-memory pages drain to zero)

# ring status bits (VK_MESA_venus_protocol.xml VkRingStatusFlagsMESA)
RING_IDLE  = 1
RING_FATAL = 2
RING_ALIVE = 4

# aperture geometry (§6b): APU_SHM_BASE window, 64 KiB pages, 32 MiB
# (APU_SHM_BYTES in g6lc_apu_pkg.sv — sized for stock Mesa's shmem pools)
APU_SHM_BASE = 0x82000000
AP_PAGE      = VGP_PAGE
AP_WORDS     = VGP_PAGES * VGP_PAGE // 4  # managed window / 4 (72 MiB)

# guest RAM layout for the script
GREQ  = 0x00004000              # request payload scratch (reused)
GRESP = 0x00010000              # response windows (0x100 stride each)

# the stock ring layout: vn_ring_get_layout(4096, 0) -- Mesa
# vn_ring.c struct layout {alignas(64) u32 head, tail, status; u8 buffer[]}
RING_HEAD_OFF   = 0
RING_TAIL_OFF   = 64
RING_STATUS_OFF = 128
RING_BUF_OFF    = 192


def splice_bytes(base_words, dst_off, src_words, src_off, n):
    """§12.3 C/5a xfer oracle: word list -> bytes, splice n src bytes at
    dst_off, back to a word list."""
    b = bytearray(b''.join(struct.pack('<I', w) for w in base_words))
    s = b''.join(struct.pack('<I', w) for w in src_words)
    b[dst_off:dst_off + n] = s[src_off:src_off + n]
    return [struct.unpack('<I', bytes(b[4 * i:4 * i + 4]))[0]
            for i in range(len(b) // 4)]


def le64(v):
    return [v & 0xFFFFFFFF, (v >> 32) & 0xFFFFFFFF]


def vg_hdr(ty, flags=0, fence=0, ctx=0, ring_idx=0):
    """virtio_gpu_ctrl_hdr = 24 bytes / 6 words."""
    return [ty, flags, fence & 0xFFFFFFFF, (fence >> 32) & 0xFFFFFFFF,
            ctx, ring_idx]


class TransportModel(ApertureState):
    """Device-side model of vgctl + vnpump + aperture + ObjTab extras.

    Mirrors the §6b engines: control-queue responses, the aperture page
    allocator, the ring table, the reply stream, and the transport
    commands themselves.  `gmem` shadows guest RAM (execbuffers live
    there); `ap` shadows the device aperture (blobs live there).
    """

    def __init__(self, model, asm, sim, rep_sim, *, dma_policy=None):
        super().__init__(AP_WORDS * 4, VGP_GUEST_BYTES, AP_PAGE, dma_policy=dma_policy)
        self.m = model
        self.asm = asm
        self.sim = sim
        self.rep_sim = rep_sim
        self.ctxs = {}                    # ctx_id -> dict
        # ring slots mirror vnpump Rings (default 64): a vector that
        # exceeds the table must see the same CreateRing fault as RTL
        self.rings = [None] * VN_RINGS
        self.ring_of = {}                 # (ctx, handle) -> slot
        self.reply = None                 # {base_w, size, pos}
        self.rep_log = []                 # (ap_byte_off, words) per reply
        self.exec_log = []                # (name, out) per replying cmd
        self.vq_seqno = 0
        self.sem_res = {}                 # semaphore handle -> resourceId
        self.stream_err = 0               # execbuf stream error flag
        self.T = {i['type_id']: n for n, i in model.cmd_info.items()}
        self.ACT = {i['type_id']: i['act']['class']
                    for n, i in model.cmd_info.items()}

    def reply_put(self, rep):
        """Append a front reply at the reply cursor (word writes)."""
        if not rep or self.reply is None:
            return
        base_w = self.reply['base_w'] + (self.reply['pos'] >> 2)
        for i, w in enumerate(rep):
            self.ap[base_w + i] = w
        self.rep_log.append((base_w << 2, list(rep)))
        self.reply['pos'] += len(rep) * 4

    # ---- command-stream executor ------------------------------------------
    def exec_stream(self, get_words, nbytes, fm, ses, log, ctx,
                    ring=None, depth=0):
        """Execute `nbytes` of Venus command stream.  `get_words(off, n)`
        returns n words starting at byte offset `off` inside the stream.
        For rings, `ring` advances head-wise per command; linear streams
        (execbuffers, ExecuteCommandStreams windows) pass ring=None.
        Returns (consumed_bytes, fatal)."""
        pos = 0
        fatal = False
        while pos * 4 < nbytes and not fatal:
            words = get_words(pos, (nbytes - pos * 4) // 4)
            rec = self.sim.run(words)
            name = self.T.get(rec['type'], '?')
            if rec['fault']:
                fatal = True
                break
            cmdw = words[:rec['words']]
            if self.ACT.get(rec['type']) == 'TRANSPORT':
                fatal = self.t_cmd(name, cmdw, rec, fm, ses, log, ctx,
                                   depth)
            else:
                out = fm.step(name, None, cmdw, rec, self.rep_sim, ses)
                if rep_dbg:
                    sys.stderr.write('REPDBG %s off=%d rep=%s\n' % (
                        name,
                        (self.reply['base_w'] +
                         (self.reply['pos'] >> 2)) << 2
                        if self.reply is not None else -1,
                        ' '.join('%08x' % w for w in (out['rep'] or []))))
                self.reply_put(out['rep'])
                if out['rep']:
                    self.exec_log.append((name, out))
            # vn_ring advances head only after the command's reply and
            # side effects complete; a fatal error leaves head at the
            # faulting command
            if fatal:
                break
            pos += rec['words']
            if ring is not None:
                ring['head'] = ring['head0'] + pos * 4
                self.ap[ring['head_base_w']] = ring['head'] & 0xFFFFFFFF
                log.append('ring%d %s head=%d'
                           % (ring['slot'], name, ring['head']))
        return pos * 4, fatal

    def drain_ring(self, ring, fm, ses, log):
        """Consume [head, tail) of one ring (models vnpump's poll)."""
        if ring['fatal']:
            return
        tail = self.ap[ring['tail_base_w']] & 0xFFFFFFFF
        if tail <= ring['head']:
            return
        ring['head0'] = ring['head']
        h0 = ring['head0']
        mask = ring['buf_size'] - 1

        def get(off, n, h0=h0):
            return [self.ap[ring['buf_base_w'] +
                            (((h0 + off * 4 + i * 4) & mask) >> 2)]
                    for i in range(n)]

        _cons, fatal = self.exec_stream(get, tail - ring['head'],
                                        fm, ses, log, ring['ctx'],
                                        ring=ring)
        if fatal:
            ring['fatal'] = True
            self.ap[ring['status_base_w']] |= RING_FATAL
            log.append('ring%d FATAL head=%d'
                       % (ring['slot'], ring['head']))
        ring['idle_count'] = 0

    def kill_ctx(self, ctx):
        """vgctl CTX_DESTROY -> vnpump ctx-kill (§12.3 5b-r2): every live
        ring of the context retires silently -- live<=0 with NO status
        write and NO head publication, and a stale in-flight stream of
        that ctx may not write either once its slot is gone (same guard
        shape as ring_overlap).  ring_overlap stays as defence in depth
        for reuse without a kill."""
        for i, r in enumerate(self.rings):
            if r is not None and r['ctx'] == ctx:
                del self.ring_of[(ctx, r['handle'])]
                self.rings[i] = None

    # ---- transport commands ------------------------------------------------
    def t_cmd(self, name, w, rec, fm, ses, log, ctx, depth):
        """Execute one TRANSPORT command; w = raw command words.
        Returns True on a fatal stream error."""

        def u64(i):
            return w[i] | (w[i + 1] << 32)

        if name == 'vkSetReplyCommandStreamMESA':
            # 0:type 1:flags 2-3:presence64 4:rid 5-6:offset 7-8:size
            rid, off, size = w[4], u64(5), u64(7)
            b = self.blob_of(rid)
            if b is None or off + size > b['size']:
                return True
            self.reply = {'base_w': b['base_w'] + (off >> 2),
                          'size': size, 'pos': 0}
        elif name == 'vkSeekReplyCommandStreamMESA':
            pos = u64(2)
            if self.reply is None or pos > self.reply['size']:
                return True
            self.reply['pos'] = pos
        elif name == 'vkExecuteCommandStreamsMESA':
            if depth:
                return True           # nesting depth 1 only
            n = w[2]
            pos_of = 5 + 5 * n + 2    # streams end + array_size u64
            positions = [u64(pos_of + 2 * i) for i in range(n)]
            for i in range(n):
                s = 5 + 5 * i
                rid, off, size = w[s], u64(s + 1), u64(s + 3)
                b = self.blob_of(rid)
                if b is None or off + size > b['size']:
                    log.append('XSDBG stream%d rid=%x off=%x size=%x b=%s'
                               % (i, rid, off, size, b))
                    return True
                if self.reply is not None:
                    self.reply['pos'] = positions[i]
                bw = b['base_w'] + (off >> 2)

                def getw(o, nn, bw=bw):
                    return [self.ap[bw + o + j] for j in range(nn)]
                _c, fatal = self.exec_stream(getw, size, fm, ses, log,
                                             ctx, depth=depth + 1)
                if fatal:
                    log.append('XSDBG stream%d inner fatal' % i)
                    return True
        elif name == 'vkCreateRingMESA':
            # 0:type 1:flags 2-3:ring 4-5:pres64 6:sType
            # 7..: chain (2 + 4n words), then self fields at 9+4n
            cn = len(rec['chain'])
            f = 9 + 4 * cn
            (flags, rid, off, size, idle, head_o, tail_o, stat_o,
             buf_o, buf_s, ext_o, ext_s) = (
                w[f], w[f + 1], u64(f + 2), u64(f + 4), u64(f + 6),
                u64(f + 8), u64(f + 10), u64(f + 12), u64(f + 14),
                u64(f + 16), u64(f + 18), u64(f + 20))
            handle = u64(2)
            b = self.blob_of(rid)
            if (b is None or (ctx, handle) in self.ring_of
                    or all(r is not None for r in self.rings)
                    or off + size > b['size']
                    or buf_s == 0 or (buf_s & (buf_s - 1))
                    or buf_o + buf_s > size
                    or head_o + 4 > size or tail_o + 4 > size
                    or stat_o + 4 > size
                    or ext_o + ext_s > size):
                return True
            slot = next(i for i, r in enumerate(self.rings) if r is None)
            base_w = b['base_w'] + (off >> 2)
            # the new ring claims its window; a stale slot whose tail
            # or buffer lies inside belonged to a ring whose shmem the
            # guest reused without vkDestroyRingMESA (process exit frees
            # the blob while the device slot stays live) -- retire it
            # silently so its stale head can never mis-frame or
            # FATAL-poison the new owner's stream (mirrors vnpump)
            win_hi = base_w + (size >> 2)
            for i, r in enumerate(self.rings):
                if r is not None and (
                        base_w <= r['tail_base_w'] < win_hi or
                        base_w <= r['buf_base_w'] < win_hi or
                        (r['buf_base_w'] <= base_w <
                         r['buf_base_w'] + (r['buf_size'] >> 2))):
                    del self.ring_of[(r['ctx'], r['handle'])]
                    self.rings[i] = None
            ring = {'slot': slot, 'handle': handle, 'rid': rid,
                    'ctx': ctx, 'idle_to': min(idle, IDLE_TO_MAX),
                    'head': 0,
                    'head_base_w': base_w + (head_o >> 2),
                    'tail_base_w': base_w + (tail_o >> 2),
                    'status_base_w': base_w + (stat_o >> 2),
                    'buf_base_w': base_w + (buf_o >> 2),
                    'buf_size': buf_s,
                    'extra_base_w': base_w + (ext_o >> 2),
                    'extra_size': ext_s, 'fatal': False,
                    'idle_count': 0}
            self.rings[slot] = ring
            self.ring_of[(ctx, handle)] = slot
            # device publishes ALIVE at create (head/tail already 0)
            self.ap[ring['status_base_w']] = RING_ALIVE
        elif name == 'vkDestroyRingMESA':
            handle = u64(2)
            slot = self.ring_of.pop((ctx, handle), None)
            if slot is None:
                return True
            self.rings[slot] = None
        elif name == 'vkNotifyRingMESA':
            handle = u64(2)
            slot = self.ring_of.get((ctx, handle))
            if slot is None:
                return True
            r = self.rings[slot]
            self.ap[r['status_base_w']] &= ~RING_IDLE
            r['idle_count'] = 0
        elif name == 'vkWriteRingExtraMESA':
            handle, off, val = u64(2), u64(4), w[6]
            slot = self.ring_of.get((ctx, handle))
            if slot is None:
                return True
            r = self.rings[slot]
            if off + 4 > r['extra_size']:
                return True
            self.ap[r['extra_base_w'] + (off >> 2)] = val
        elif name == 'vkSubmitVirtqueueSeqnoMESA':
            if u64(4) > self.vq_seqno:
                self.vq_seqno = u64(4)
        elif name == 'vkWaitVirtqueueSeqnoMESA':
            if u64(2) > self.vq_seqno:
                return True            # model: never blocks in fixture
        elif name == 'vkWaitRingSeqnoMESA':
            handle, sq = u64(2), u64(4)
            slot = self.ring_of.get((ctx, handle))
            if slot is None or self.rings[slot]['head'] < sq:
                return True
        elif name == 'vkImportSemaphoreResourceMESA':
            # 0:type 1:flags 2-3:device 4-5:presence64 6:sType
            # 7..: pNext chain headers+bodies, then the struct's own
            # members — semaphore u64 and resourceId u32 always close
            # the command (they follow the chain in wire order).
            sem, rid = u64(len(w) - 3), w[-1]
            # resourceId 0 is the signaled sync-fd payload sentinel
            # (virglrenderer asserts resourceId==0, no blob lookup); a
            # nonzero rid must resolve to a live mapped blob.
            if sem == 0 or (rid != 0 and self.blob_of(rid) is None):
                return True
            self.sem_res[sem] = rid
        elif name == 'vkWaitSemaphoreResourceMESA':
            # 0:type 1:flags 2-3:device 4-5:semaphore
            rid = self.sem_res.get(u64(4))
            # rid None = device-only semaphore (never imported): the
            # device has no per-semaphore signal state — submit
            # signal/wait arrays are host-side in venus, matching the
            # RTL's wait-for-idle (any live ring's pending submissions
            # or fatal state blocks).  A bound rid (incl. the 0
            # signaled sentinel, which matches no ring) keeps the
            # resource-scoped drain check.
            for r in self.rings:
                if r is None or (rid is not None and r['rid'] != rid):
                    continue
                tail = self.ap[r['tail_base_w']] & 0xFFFFFFFF
                if r['fatal'] or tail > r['head']:
                    return True            # would block / device lost
        else:
            return True                # unhandled transport command
        return False


# ---------------------------------------------------------------------------
# guest-script builder (§6b exit scenario) + vector emission
# ---------------------------------------------------------------------------

RING0_H = 0x100          # ring handle values the driver picks
RING1_H = 0x101
RING2_H = 0x102
RING3_H = 0x103

RES_RING0  = 100         # resource ids
RES_REPLY  = 101
RES_RING1  = 102
RES_EXEC   = 103
RES_RELOC  = 104         # kernel-offset relocation coverage blob
RES_REPLY_X = 105        # xstreams: ≥128 KiB reply window so a
                         # reply position ≥ 0x10000 is legal

CTX_ID = 4

RING0_SIZE = RING_BUF_OFF + 2048              # 2240
RING1_SIZE = RING_BUF_OFF + 4096 + 256        # +extra
EXEC_SIZE  = 4096
REPLY_SIZE = 16384
IDLE_TO    = 300                              # idleTimeout cycles
IDLE_TO_MAX = 32                            # RTL IdleToMax poll-round clamp


def _f32(v):
    """round-trip through binary32."""
    return struct.unpack('<f', struct.pack('<f', v))[0]


def _f2i_rne(v):
    """fpnew F2I round-to-nearest-even on an f32-rounded value."""
    f = math.floor(v)
    d = v - f
    if d > 0.5 or (d == 0.5 and f & 1):
        return f + 1
    return f


def gfx_tri_coverage(verts, vp, sc, cw, ch, front_ccw, cull):
    """G1c reference rasterizer for one 3-vertex TRIANGLE_LIST
    primitive — mirrors the g6lc_apu_rast integer path exactly:
    f32 viewport transform (FMADD-shaped like the fpnew chain), F2I
    RNE to 16.8 fixed point, 64-bit edge functions at pixel centres,
    the top-left rule, and the pre-swap-area cull decision.

    verts = [(x,y,z,w)]*3 in clip space; vp = (x,y,w,h,minz,maxz)
    float bit-level values; sc = (x,y,w,h) integer scissor.
    -> set of covered (px, py)."""
    vphw = _f32(_f32(vp[2]) * 0.5)
    vphh = _f32(_f32(vp[3]) * 0.5)
    fma = getattr(math, 'fma', lambda a, b, c: a * b + c)
    vx, vy = [], []
    for (x, y, _z, w) in verts:
        rcp = _f32(1.0 / _f32(w))
        nx = _f32(_f32(x) * rcp)
        ny = _f32(_f32(y) * rcp)
        sx = _f32(fma(_f32(nx + 1.0), vphw, _f32(vp[0])))
        sy = _f32(fma(_f32(ny + 1.0), vphh, _f32(vp[1])))
        vx.append(_f2i_rne(_f32(sx * 256.0)))
        vy.append(_f2i_rne(_f32(sy * 256.0)))
    area = ((vx[1] - vx[0]) * (vy[2] - vy[0])
            - (vx[2] - vx[0]) * (vy[1] - vy[0]))
    # pre-swap-area cull (S_PR_AREA): Vulkan's signed area is the
    # negated shoelace, so CCW front-facing means area < 0 here
    if area == 0:
        return set()
    front = (area < 0) == front_ccw
    if (front and cull & 1) or (not front and cull & 2):
        return set()
    if area < 0:
        vx[1], vx[2] = vx[2], vx[1]
        vy[1], vy[2] = vy[2], vy[1]
    # post-swap order: edge k anchored at v[k+1] toward v[k+2];
    # tl[k] = goes "up" (anchor.y > end.y) or horizontal right
    ex, ey, edx, edy, tl = [], [], [], [], []
    for k in range(3):
        a, b = (k + 1) % 3, (k + 2) % 3
        ex.append(vx[a])
        ey.append(vy[a])
        edx.append(vx[b] - vx[a])
        edy.append(vy[b] - vy[a])
        tl.append(vy[a] > vy[b] or (vy[a] == vy[b] and vx[a] < vx[b]))
    cov = set()
    scx, scy, scw, sch = sc
    for py in range(ch):
        cpy = py * 256 + 128
        if py < scy or py >= scy + sch:
            continue
        for px in range(cw):
            if px < scx or px >= scx + scw:
                continue
            cpx = px * 256 + 128
            inside = True
            for k in range(3):
                e = (edx[k] * (cpy - ey[k])
                     - edy[k] * (cpx - ex[k]))
                if e < 0 or (e == 0 and not tl[k]):
                    inside = False
                    break
            if inside:
                cov.add((px, py))
    return cov


def _msaa_xy(ns, s):
    """MSAA sample sub-pixel offsets, bit-exact mirror of g6lc_apu_rast
    f_msaa_x/f_msaa_y: 8-bit fractions of a pixel ([0..255], 128 = centre).
    ns = sampleCount in {1,2,4} (matching f_msaa_x's dr_q.msaa_samples);
    callers pass 1<<log2(samples).  s indexes the sample."""
    if ns == 2:                       # 2x: diagonal (0.75,0.75)/(0.25,0.25)
        return (192, 192) if s == 0 else (64, 64)
    if ns == 4:                       # 4x rotated grid
        return ((96, 32), (224, 96), (32, 160), (160, 224))[s]
    return (128, 128)                 # 1x: pixel centre


def gfx_msaa_coverage(verts, vp, sc, cw, ch, front_ccw, cull, ns):
    """MSAA per-sample coverage oracle — mirrors g6lc_apu_rast f_mscov:
    identical vertex transform / edge setup / top-left rule / cull as
    gfx_tri_coverage, but the inside-test runs at each sample's sub-pixel
    position (px*256 + fx, py*256 + fy) rather than the pixel centre
    (px*256+128).  ns = log2(sampleCount); ns==0 reduces to
    gfx_tri_coverage with every covered pixel reporting mask bit0.

    -> {(px,py): mask} where mask bit s = sample s covered (s < 2**ns)."""
    vphw = _f32(_f32(vp[2]) * 0.5)
    vphh = _f32(_f32(vp[3]) * 0.5)
    fma = getattr(math, 'fma', lambda a, b, c: a * b + c)
    vx, vy = [], []
    for (x, y, _z, w) in verts:
        rcp = _f32(1.0 / _f32(w))
        nx = _f32(_f32(x) * rcp)
        ny = _f32(_f32(y) * rcp)
        sx = _f32(fma(_f32(nx + 1.0), vphw, _f32(vp[0])))
        sy = _f32(fma(_f32(ny + 1.0), vphh, _f32(vp[1])))
        vx.append(_f2i_rne(_f32(sx * 256.0)))
        vy.append(_f2i_rne(_f32(sy * 256.0)))
    area = ((vx[1] - vx[0]) * (vy[2] - vy[0])
            - (vx[2] - vx[0]) * (vy[1] - vy[0]))
    if area == 0:
        return {}
    front = (area < 0) == front_ccw
    if (front and cull & 1) or (not front and cull & 2):
        return {}
    if area < 0:
        vx[1], vx[2] = vx[2], vx[1]
        vy[1], vy[2] = vy[2], vy[1]
    ex, ey, edx, edy, tl = [], [], [], [], []
    for k in range(3):
        a, b = (k + 1) % 3, (k + 2) % 3
        ex.append(vx[a])
        ey.append(vy[a])
        edx.append(vx[b] - vx[a])
        edy.append(vy[b] - vy[a])
        tl.append(vy[a] > vy[b] or (vy[a] == vy[b] and vx[a] < vx[b]))
    nsamp = 1 << ns
    cov = {}
    scx, scy, scw, sch = sc
    for py in range(ch):
        if py < scy or py >= scy + sch:
            continue
        for px in range(cw):
            if px < scx or px >= scx + scw:
                continue
            mask = 0
            for s in range(nsamp):
                fx, fy = _msaa_xy(nsamp, s)
                cpx = px * 256 + fx
                cpy = py * 256 + fy
                inside = True
                for k in range(3):
                    e = (edx[k] * (cpy - ey[k])
                         - edy[k] * (cpx - ex[k]))
                    if e < 0 or (e == 0 and not tl[k]):
                        inside = False
                        break
                if inside:
                    mask |= 1 << s
            if mask:
                cov[(px, py)] = mask
    return cov


def msaa_resolve_px(sw, ns):
    """Box-average resolve of ONE dst pixel's stored MSAA samples -> the
    packed resolved texel.  sw = [w_s0..w_s{N-1}] packed u32 words in
    sample order; ns = log2(sampleCount) so N = 1<<ns.

    UNORM8 RGBA model (byte c = channel c, the common resolve target):
    each channel averages its N stored bytes round-half-up —
    (sum + N/2) >> log2(N).  This is the contract the RTL resolve must
    match; covered samples carry the fragment colour, uncovered carry
    the clear/prior sample value, so the caller supplies the actual
    per-sample stored words (not a coverage-weighted shortcut).

    -> packed u32 resolved word.  N==1 returns sw[0] unchanged."""
    n = 1 << ns
    if n <= 1 or not sw:
        return sw[0] if sw else 0
    out = 0
    for c in range(4):
        s = 0
        for w in sw:
            s += (w >> (8 * c)) & 0xFF
        v = (s + (n >> 1)) >> ns
        if v > 0xFF:
            v = 0xFF
        out |= v << (8 * c)
    return out


def _f32_lt_bits(a, b):
    """f32-less-than on raw bit patterns — bit-exact mirror of
    g6lc_apu_rast f_f32_lt (both-zero -> false; sign-differ -> a's sign;
    same-sign -> unsigned compare, inverted for negatives)."""
    if (a & 0x7FFFFFFF) == 0 and (b & 0x7FFFFFFF) == 0:
        return False
    if (a >> 31) != (b >> 31):
        return bool(a >> 31)
    return (a > b) if (a >> 31) else (a < b)


def _a2c_mask(alpha_f, ns):
    """alphaToCoverage sample mask — bit-exact mirror of g6lc_apu_rast
    f_a2c.  alpha_f = fragment alpha as an f32 value; ns = sample COUNT
    {1,2,4}.  Sample s covered iff alpha >= (s+1)/ns (fixed thresholds,
    low indices first) -> popcount = floor(alpha*ns).  ns not in {2,4}
    -> 4'hF (single-sample a2c is degenerate)."""
    ab = struct.unpack('<I', struct.pack('<f', _f32(alpha_f)))[0]
    if ns == 4:
        thr = (0x3E800000, 0x3F000000, 0x3F400000, 0x3F800000)
    elif ns == 2:
        thr = (0x3F000000, 0x3F800000)
    else:
        return 0xF
    m = 0
    for s in range(ns):
        if not _f32_lt_bits(ab, thr[s]):
            m |= 1 << s
    return m


def gfx_strip_coverage(verts, vp, sc, cw, ch, front_ccw, cull):
    """TRIANGLE_STRIP coverage: decompose the sliding vertex window into
    per-primitive triangles and union gfx_tri_coverage.  Even primitives
    keep order (v_t, v_t+1, v_t+2); odd primitives swap slots 1/2
    (v_t, v_t+2, v_t+1) so every triangle shares one winding — mirrors
    g6lc_apu_rast f_pi's strip arm.  Shared edges are owned by exactly
    one triangle under the top-left rule, so the union is disjoint."""
    cov = set()
    for t in range(len(verts) - 2):
        if t & 1:
            tri = (verts[t], verts[t + 2], verts[t + 1])
        else:
            tri = (verts[t], verts[t + 1], verts[t + 2])
        cov |= gfx_tri_coverage(tri, vp, sc, cw, ch, front_ccw, cull)
    return cov


def gfx_fan_coverage(verts, vp, sc, cw, ch, front_ccw, cull):
    """TRIANGLE_FAN coverage: every triangle anchors slot 0 at vertex 0
    and slides the (t+1, t+2) pair — (v0, v_t+1, v_t+2) — mirroring
    g6lc_apu_rast f_pi's fan arm."""
    cov = set()
    for t in range(len(verts) - 2):
        cov |= gfx_tri_coverage((verts[0], verts[t + 1], verts[t + 2]),
                                vp, sc, cw, ch, front_ccw, cull)
    return cov


def _line_w_px(lw):
    """Mirror g6lc_apu_rast f_line_w: fp32 bits -> clamped integer pixel
    width [1,64].  <=1.5 (or negative) -> 1; >=64.0 -> 64; else the
    significand is scaled by 2^(exp-150) with round-half-up."""
    if (lw >> 31) or lw < 0x3FC00000:
        return 1
    exp = (lw >> 23) & 0xFF
    if exp >= 133:
        return 64
    sig = (1 << 23) | (lw & 0x7FFFFF)
    val = (sig + (1 << (149 - exp))) >> (150 - exp)
    if val == 0:
        return 1
    return 64 if val > 64 else (val & 0x7F)


def gfx_line_coverage(verts, vp, sc, cw, ch, stipple=None, line_width=None):
    """G1c reference rasterizer for one LINE_LIST segment — mirrors the
    g6lc_apu_rast S_LN_* integer path: the same f32 viewport transform +
    F2I RNE to 16.8 fixed, then vxi>>>8 to integer pixels and the
    lerr = ldx - ldy Bresenham (diagonal/x/y step branches), inclusive
    of both endpoints, scissor-clipped like S_LN_PIX.

    verts = [(x,y,z,w)]*2 in clip space; vp/sc as gfx_tri_coverage.
    stipple = optional (enable, factor, pattern): when set, a candidate
    emits only when bit (step//factor)&0xF of the 16-bit pattern is set —
    the same per-primitive lstip_q sequence the raster applies.
    line_width = optional fp32 bits (vkCmdSetLineWidth dynamic override or
    create-info lineWidth): f_line_w clamps it to [1,64] pixels and each
    stipple-passed Bresenham step expands into a perpendicular band
    (X-major offsets Y, else X) — the RTL lw_lo/lw_hi/lw_off/lw_xmaj
    sequence.  None or 1.0f keeps single-pixel coverage.
    -> set of covered (px, py)."""
    vphw = _f32(_f32(vp[2]) * 0.5)
    vphh = _f32(_f32(vp[3]) * 0.5)
    fma = getattr(math, 'fma', lambda a, b, c: a * b + c)

    def to_pix(v):
        x, y, _z, w = v
        rcp = _f32(1.0 / _f32(w))
        nx = _f32(_f32(x) * rcp)
        ny = _f32(_f32(y) * rcp)
        sx = _f32(fma(_f32(nx + 1.0), vphw, _f32(vp[0])))
        sy = _f32(fma(_f32(ny + 1.0), vphh, _f32(vp[1])))
        vxi = _f2i_rne(_f32(sx * 256.0))
        vyi = _f2i_rne(_f32(sy * 256.0))
        return (vxi >> 8, vyi >> 8)

    (x0, y0), (x1, y1) = to_pix(verts[0]), to_pix(verts[1])
    ldx = abs(x0 - x1)
    ldy = abs(y0 - y1)
    xs = 1 if x0 < x1 else -1
    ys = 1 if y0 < y1 else -1
    lerr = ldx - ldy
    lx, ly = x0, y0
    scx, scy, scw, sch = sc
    cov = set()
    fac = pat = 0
    if stipple is not None:
        _en, fac, pat = stipple
        fac = fac or 1
    lw = _line_w_px(line_width) if line_width is not None else 1
    lw_lo = -((lw - 1) >> 1)
    lw_hi = lw >> 1
    xmaj = ldx >= ldy
    step = 0
    while True:
        # S_LN_PIX: a step emits only when, when stippled, the pattern bit
        # for this step is set; the whole perpendicular band then shares
        # that decision and each band pixel is scissor-clipped on its own
        # offset coordinate (ln_lxe_w/ln_lye_w), matching the RTL.
        if stipple is None or (pat >> ((step // fac) & 0xF)) & 1:
            if lw <= 1:
                band = ((lx, ly),)
            elif xmaj:
                band = ((lx, ly + off)
                        for off in range(lw_lo, lw_hi + 1))
            else:
                band = ((lx + off, ly)
                        for off in range(lw_lo, lw_hi + 1))
            for bx, by in band:
                if not (bx < 0 or by < 0 or bx < scx or by < scy or
                        bx >= scx + scw or by >= scy + sch):
                    cov.add((bx, by))
        step += 1
        # S_LN_STEP: terminate on the far endpoint, else Bresenham step
        if lx == x1 and ly == y1:
            break
        e2 = 2 * lerr
        if e2 > -ldy and e2 < ldx:
            lerr += ldx - ldy
            lx += xs
            ly += ys
        elif e2 > -ldy:
            lerr -= ldy
            lx += xs
        else:
            lerr += ldx
            ly += ys
    return cov


def gfx_restart_coverage(stream, topo, vp, sc, cw, ch, front_ccw, cull):
    """Primitive-restart coverage oracle: `stream` is the per-index-slot
    vertex list in draw order with None marking each restart sentinel
    (the fetch stage emits a placeholder record there that the raster
    skips).  The stream is split into sentinel-free runs and each run is
    assembled into primitives independently — no primitive straddles a
    break — then coverage is unioned per topology, mirroring the raster's
    break-aware prim_records table.  Incomplete trailing groups within a
    run are dropped (Vulkan restart semantics).

    topo uses the raster codes 0..5; vp/sc/cw/ch/front_ccw/cull match the
    per-topology oracles.  -> set of covered (px, py)."""
    runs, cur = [], []
    for v in stream:
        if v is None:
            if cur:
                runs.append(cur)
                cur = []
        else:
            cur.append(v)
    if cur:
        runs.append(cur)
    cov = set()
    for run in runs:
        n = len(run)
        if topo == 0:
            # POINT_LIST: one fragment per vertex at its screen pixel
            vphw = _f32(_f32(vp[2]) * 0.5)
            vphh = _f32(_f32(vp[3]) * 0.5)
            fma = getattr(math, 'fma', lambda a, b, c: a * b + c)
            x_lo = max(sc[0], int(math.floor(vp[0])))
            x_hi = min(sc[0] + sc[2], int(math.ceil(vp[0] + vp[2])))
            y_lo = max(sc[1], int(math.floor(vp[1])))
            y_hi = min(sc[1] + sc[3], int(math.ceil(vp[1] + vp[3])))
            for (x, y, _z, w) in run:
                rcp = _f32(1.0 / _f32(w))
                nx = _f32(_f32(x) * rcp)
                ny = _f32(_f32(y) * rcp)
                sx = _f32(fma(_f32(nx + 1.0), vphw, _f32(vp[0])))
                sy = _f32(fma(_f32(ny + 1.0), vphh, _f32(vp[1])))
                px, py = (_f2i_rne(_f32(sx * 256.0)) >> 8,
                          _f2i_rne(_f32(sy * 256.0)) >> 8)
                if x_lo <= px < x_hi and y_lo <= py < y_hi:
                    cov.add((px, py))
        elif topo == 1:
            for k in range(0, n - 1, 2):
                cov |= gfx_line_coverage((run[k], run[k + 1]),
                                         vp, sc, cw, ch)
        elif topo == 2:
            for k in range(n - 1):
                cov |= gfx_line_coverage((run[k], run[k + 1]),
                                         vp, sc, cw, ch)
        elif topo == 3:
            for k in range(0, n - 2, 3):
                cov |= gfx_tri_coverage((run[k], run[k + 1], run[k + 2]),
                                        vp, sc, cw, ch, front_ccw, cull)
        elif topo == 4:
            cov |= gfx_strip_coverage(run, vp, sc, cw, ch,
                                      front_ccw, cull)
        else:  # topo == 5
            cov |= gfx_fan_coverage(run, vp, sc, cw, ch,
                                    front_ccw, cull)
    return cov


def _f32bits(f):
    """python float (already f32-valued) -> its IEEE754 binary32 bits."""
    return struct.unpack('<I', struct.pack('<f', f))[0]


def gfx_grad_pixels(verts, cols, vp, sc, cw, ch, front_ccw, cull):
    """Bit-exact per-pixel smooth-varying interpolation oracle for one
    TRIANGLE_LIST primitive — mirrors the g6lc_apu_rast fpnew sequence:
    f32 viewport transform -> F2I RNE 16.8 screen coords, 64-bit edge
    functions + top-left rule, then per covered fragment
      e_k>>>shf ->I2F-> *rcpa(=1/area) -> *vrw(=1/w) ->
      ADD(pv0+pv1) -> ADD(+pv2) -> DIV(1/sum)=rs
    and per colour component
      MUL(pv0*V0) -> FMADD(pv1*V1,+) -> FMADD(pv2*V2,+) -> MUL(*rs)
    finally f_f32_u8 per channel packed R|G<<8|B<<16|A<<24.

    verts = [(x,y,z,w)]*3 clip space; cols = [(r,g,b,a)]*3 vertex
    colours in DRAW order — the oracle applies the rasterizer's
    area<0 slot-1/2 swap to positions AND colours together (the RTL
    varying prefetch reads the mirrored vertex record, so var_q[k]
    tracks the post-swap vertex).  vp/sc/cw/ch/front_ccw/cull as
    gfx_tri_coverage.  -> {(px,py): (r,g,b,a) f32 vec4} — the
    interpolated FS-input varying, pre-writeback (pack via _u8pack or
    feed an FS expression first)."""
    vphw = _f32(_f32(vp[2]) * 0.5)
    vphh = _f32(_f32(vp[3]) * 0.5)
    fma = getattr(math, 'fma', lambda a, b, c: a * b + c)
    vx, vy, ws = [], [], []
    for (x, y, _z, w) in verts:
        rcp = _f32(1.0 / _f32(w))
        nx = _f32(_f32(x) * rcp)
        ny = _f32(_f32(y) * rcp)
        sx = _f32(fma(_f32(nx + 1.0), vphw, _f32(vp[0])))
        sy = _f32(fma(_f32(ny + 1.0), vphh, _f32(vp[1])))
        vx.append(_f2i_rne(_f32(sx * 256.0)))
        vy.append(_f2i_rne(_f32(sy * 256.0)))
        ws.append(_f32(w))
    cols = [(r,g,b,a) for (r,g,b,a) in cols]
    area = ((vx[1] - vx[0]) * (vy[2] - vy[0])
            - (vx[2] - vx[0]) * (vy[1] - vy[0]))
    if area == 0:
        return {}
    front = (area < 0) == front_ccw
    if (front and cull & 1) or (not front and cull & 2):
        return {}
    if area < 0:
        vx[1], vx[2] = vx[2], vx[1]
        vy[1], vy[2] = vy[2], vy[1]
        ws[1], ws[2] = ws[2], ws[1]
        cols[1], cols[2] = cols[2], cols[1]
        area = -area
    # post-swap edges: edge k anchored at v[k+1] toward v[k+2]
    ex, ey, edx, edy, tl = [], [], [], [], []
    for k in range(3):
        a, b = (k + 1) % 3, (k + 2) % 3
        ex.append(vx[a]); ey.append(vy[a])
        edx.append(vx[b] - vx[a]); edy.append(vy[b] - vy[a])
        tl.append(vy[a] > vy[b] or (vy[a] == vy[b] and vx[a] < vx[b]))
    # shf normalises area_q to ~28 bits; rcpa = DIV(1.0, I2F(area>>shf))
    bl = area.bit_length()
    shf = (bl - 1) - 28 if bl - 1 > 28 else 0
    area_f = _f32(float((area >> shf) & 0xFFFFFFFF))
    rcpa = _f32(1.0 / area_f)
    # vrw_k = DIV(1.0, w_k); w=1.0 -> exact 1.0 for vs_pos3
    vrw = [_f32(1.0 / w) for w in ws]

    def edge_f32(e):
        # 32'(e>>>shf) then signed I2F RNE -> f32 value
        v = (e >> shf) & 0xFFFFFFFF
        if v & 0x80000000:
            v -= 0x100000000
        return _f32(float(v))

    out = {}
    scx, scy, scw, sch = sc
    for py in range(ch):
        if py < scy or py >= scy + sch:
            continue
        cpy = py * 256 + 128
        for px in range(cw):
            if px < scx or px >= scx + scw:
                continue
            cpx = px * 256 + 128
            es = []
            inside = True
            for k in range(3):
                e = edx[k] * (cpy - ey[k]) - edy[k] * (cpx - ex[k])
                if e < 0 or (e == 0 and not tl[k]):
                    inside = False
                    break
                es.append(e)
            if not inside:
                continue
            # lam_k = edge_f32 * rcpa ; pv_k = lam_k * vrw_k
            lam = [edge_f32(es[k]) for k in range(3)]
            pv = [_f32(lam[k] * rcpa) for k in range(3)]
            pv = [_f32(pv[k] * vrw[k]) for k in range(3)]
            s01 = _f32(pv[0] + pv[1])      # ADD b+c
            s012 = _f32(s01 + pv[2])       # ADD b+c
            rs = _f32(1.0 / s012)          # DIV 1/sum
            vec = []
            for c in range(4):
                v0 = cols[0][c]; v1 = cols[1][c]; v2 = cols[2][c]
                t0 = _f32(pv[0] * v0)                    # MUL
                t1 = _f32(fma(pv[1], v1, t0))            # FMADD
                t2 = _f32(fma(pv[2], v2, t1))            # FMADD
                vec.append(_f32(t2 * rs))                # MUL
            out[(px, py)] = tuple(vec)
    return out


def gfx_interp_map(verts, cols, vp, sc, positions):
    """Perspective-correct smooth-varying interpolation at ARBITRARY
    pixel positions — the helper-lane counterpart of gfx_grad_pixels.
    Same fpnew sequence (viewport transform -> 16.8 screen coords ->
    edge fns -> rcpa -> vrw -> pv -> rs -> weighted sum) but evaluates
    each requested (px,py) WITHOUT the coverage early-out, so positions
    outside the triangle return the extrapolated value a helper
    invocation would compute for quad derivatives.  Returns
    {(px,py): (r,g,b,a) f32 vec4}."""
    vphw = _f32(_f32(vp[2]) * 0.5)
    vphh = _f32(_f32(vp[3]) * 0.5)
    fma = getattr(math, 'fma', lambda a, b, c: a * b + c)
    vx, vy, ws = [], [], []
    for (x, y, _z, w) in verts:
        rcp = _f32(1.0 / _f32(w))
        nx = _f32(_f32(x) * rcp)
        ny = _f32(_f32(y) * rcp)
        sx = _f32(fma(_f32(nx + 1.0), vphw, _f32(vp[0])))
        sy = _f32(fma(_f32(ny + 1.0), vphh, _f32(vp[1])))
        vx.append(_f2i_rne(_f32(sx * 256.0)))
        vy.append(_f2i_rne(_f32(sy * 256.0)))
        ws.append(_f32(w))
    cols = [(r, g, b, a) for (r, g, b, a) in cols]
    area = ((vx[1] - vx[0]) * (vy[2] - vy[0])
            - (vx[2] - vx[0]) * (vy[1] - vy[0]))
    if area == 0:
        return {}
    if area < 0:
        vx[1], vx[2] = vx[2], vx[1]
        vy[1], vy[2] = vy[2], vy[1]
        ws[1], ws[2] = ws[2], ws[1]
        cols[1], cols[2] = cols[2], cols[1]
        area = -area
    ex, ey, edx, edy = [], [], [], []
    for k in range(3):
        a, b = (k + 1) % 3, (k + 2) % 3
        ex.append(vx[a]); ey.append(vy[a])
        edx.append(vx[b] - vx[a]); edy.append(vy[b] - vy[a])
    bl = area.bit_length()
    shf = (bl - 1) - 28 if bl - 1 > 28 else 0
    area_f = _f32(float((area >> shf) & 0xFFFFFFFF))
    rcpa = _f32(1.0 / area_f)
    vrw = [_f32(1.0 / w) for w in ws]

    def edge_f32(e):
        v = (e >> shf) & 0xFFFFFFFF
        if v & 0x80000000:
            v -= 0x100000000
        return _f32(float(v))

    out = {}
    for (px, py) in positions:
        cpx = px * 256 + 128
        cpy = py * 256 + 128
        es = [edx[k] * (cpy - ey[k]) - edy[k] * (cpx - ex[k])
              for k in range(3)]
        lam = [edge_f32(es[k]) for k in range(3)]
        pv = [_f32(lam[k] * rcpa) for k in range(3)]
        pv = [_f32(pv[k] * vrw[k]) for k in range(3)]
        s01 = _f32(pv[0] + pv[1])
        s012 = _f32(s01 + pv[2])
        rs = _f32(1.0 / s012)
        vec = []
        for c in range(4):
            v0 = cols[0][c]; v1 = cols[1][c]; v2 = cols[2][c]
            t0 = _f32(pv[0] * v0)
            t1 = _f32(fma(pv[1], v1, t0))
            t2 = _f32(fma(pv[2], v2, t1))
            vec.append(_f32(t2 * rs))
        out[(px, py)] = tuple(vec)
    return out


def _u8pack(v4):
    """(r,g,b,a) f32 vec4 -> packed RGBA8 word R|G<<8|B<<16|A<<24 via
    f_f32_u8 per channel (the ROP writeback conversion)."""
    w = 0
    for c in range(4):
        w |= cl_f32_u8(_f32bits(v4[c])) << (8 * c)
    return w


def _lopw(w, cb):
    """VkLogicOp XOR (op 6) per packed byte: result[c] = byte_c(w) ^ cb[c]
    where cb[c] is the attachment's OWN clear UNORM8 byte for channel c.
    Mirrors f_lop_pix's per-component s^d on the encoded dst byte."""
    r = 0
    for c in range(4):
        r |= (((w >> (8 * c)) & 0xFF) ^ cb[c]) << (8 * c)
    return r


def _bperm(w, p):
    """Pure channel permutation of a packed RGBA8 word: output byte i takes
    input byte p[i].  Mirrors an FS-out vec4 channel permutation committed
    to per-channel UNORM8 — the fp32->u8 encode commutes with the permute
    (same argument the att1..3 oracles rely on)."""
    r = 0
    for c in range(4):
        r |= (((w >> (8 * p[c])) & 0xFF)) << (8 * c)
    return r


def gfx_deriv_pixels(verts, cols, vp, sc, cw, ch, front_ccw, cull):
    """fs_deriv oracle: quad-lane derivatives of the smooth vcol
    varying.  vc = gfx_grad_pixels gives the interpolated f32 vcol at
    every covered pixel; each 2x2 quad is lanes
    0=TL,1=TR,2=BL,3=BR with lane=(py&1)*2+(px&1), base=(px&~1,py&~1).
    Coarse/non-suffix ops broadcast the lane-0 pair (dx=vTR-vTL,
    dy=vBL-vTL); fine ops take the per-lane row/col pair
    (dxFine: top row vTR-vTL / bottom vBR-vBL; dyFine: left col
    vBL-vTL / right vBR-vTR).  All subtractions are f32.  fs_deriv:
      o.r=dFdx(vcol.r)coarse  o.g=dFdy(vcol.g)coarse
      o.b=fwidth(vcol.b)coarse=|dx|+|dy|
      o.a=dFdxFine(vcol.a)+dPdyCoarse(vcol.a)+fwidthFine(vcol.a)
    -> {(px,py): packed RGBA8 word}."""
    vc = gfx_grad_pixels(verts, cols, vp, sc, cw, ch, front_ccw, cull)
    out = {}
    for (px, py), v in vc.items():
        qx, qy = px & ~1, py & ~1
        vTL = vc[(qx, qy)];     vTR = vc[(qx + 1, qy)]
        vBL = vc[(qx, qy + 1)]; vBR = vc[(qx + 1, qy + 1)]

        def dxC(c):   # coarse dPdx: vTR - vTL (all lanes)
            return _f32(vTR[c] - vTL[c])

        def dyC(c):   # coarse dPdy: vBL - vTL (all lanes)
            return _f32(vBL[c] - vTL[c])

        def dxF(c):   # fine dPdxFine: own-row x-slope
            return (_f32(vTR[c] - vTL[c]) if (py & 1) == 0
                    else _f32(vBR[c] - vBL[c]))

        def dyF(c):   # fine dPdyFine: own-col y-slope
            return (_f32(vBL[c] - vTL[c]) if (px & 1) == 0
                    else _f32(vBR[c] - vTR[c]))

        def fwC(c):   # coarse fwidth = |dxC|+|dyC|
            return _f32(abs(dxC(c)) + abs(dyC(c)))

        def fwF(c):   # fine fwidth = |dxF|+|dyF|
            return _f32(abs(dxF(c)) + abs(dyF(c)))

        a_c = vc[(px, py)][3]
        _ = a_c  # vcol.a read per-lane via dxF/dyF on comp 3
        o_r = dxC(0)
        o_g = dyC(1)
        o_b = fwC(2)
        # o.a = (dFdxFine + dPdyCoarse) + fwidthFine  (OpFAdd order)
        _dxf = dxF(3); _dyc = dyC(3)
        o_a = _f32(_f32(_dxf + _dyc) + fwF(3))
        out[(px, py)] = _u8pack((o_r, o_g, o_b, o_a))
    return out


def gfx_deriv2_pixels(verts, uvs, cols4, vp, sc, cw, ch, front_ccw, cull):
    """fs_deriv2 oracle: COARSE quad-lane derivatives over TWO smooth
    varyings fed by vs_uvc — vuv (vec2, the uv attribute) and vc
    (vec4, the c attribute).  gfx_grad_pixels interpolates each with
    the same barycentric weights (same verts -> same pv/rs), so two
    calls agree per-pixel.  fs_deriv2 uses only the non-suffixed
    coarse ops:
      fwidth(vuv) -> vec2(|dxC(u)|+|dyC(u)|, |dxC(v)|+|dyC(v)|) * 8 -> o.rg
      dFdx(vc.r)  -> dxC(vc.r) * 4 + 0.5                          -> o.b
      o.a = 1.0
    dxC(comp) = vTR-vTL, dyC(comp) = vBL-vTL (f32).  uv is padded to
    (u,v,0,0) so comp0=vuv.x, comp1=vuv.y; vc comp0 = vc.r.
    -> {(px,py): packed RGBA8 word}."""
    uv4 = [(u, v, 0.0, 0.0) for (u, v) in uvs]
    vu = gfx_grad_pixels(verts, uv4, vp, sc, cw, ch, front_ccw, cull)
    vc = gfx_grad_pixels(verts, cols4, vp, sc, cw, ch, front_ccw, cull)
    out = {}
    for (px, py) in vu:
        qx, qy = px & ~1, py & ~1
        uTL = vu[(qx, qy)];     uTR = vu[(qx + 1, qy)]
        uBL = vu[(qx, qy + 1)]; uBR = vu[(qx + 1, qy + 1)]
        cTL = vc[(qx, qy)];     cTR = vc[(qx + 1, qy)]
        cBL = vc[(qx, qy + 1)]; cBR = vc[(qx + 1, qy + 1)]

        def _fw(mapT, mapB, comp):
            dx = _f32(mapT[1][comp] - mapT[0][comp])   # TR - TL
            dy = _f32(mapB[0][comp] - mapT[0][comp])   # BL - TL
            return _f32(abs(dx) + abs(dy))

        o_r = _f32(_fw((uTL, uTR), (uBL, uBR), 0) * 8.0)
        o_g = _f32(_fw((uTL, uTR), (uBL, uBR), 1) * 8.0)
        _dxr = _f32(cTR[0] - cTL[0])                  # dFdx(vc.r) coarse
        o_b = _f32(_f32(_dxr * 4.0) + 0.5)
        out[(px, py)] = _u8pack((o_r, o_g, o_b, 1.0))
    return out


def gfx_demdrv_pixels(verts, cols, vp, sc, cw, ch, front_ccw, cull):
    """fs_demote_deriv oracle: odd-x lanes demote to helpers (no write)
    but still feed quad derivatives; even-x lanes survive and emit
    (dFdxFine(v), v, vcol.g, 1).  v = ((fragx*0.5)+(fragy*0.25))+vcol.b
    evaluated as the exact f32 FMul/FAdd chain (fragx=px+0.5,
    fragy=py+0.5).  dFdxFine for an even-x lane is the x-pair
    v[px+1]-v[px] (lane|1 - lane&~1) — the demoted odd-x neighbour's v
    still counts, so v is computed for EVERY covered pixel first.
    Only even-x (px&1==0) pixels appear in the result; odd-x fall back
    to clr_w.  -> {(px,py): packed RGBA8 word}."""
    vc = gfx_grad_pixels(verts, cols, vp, sc, cw, ch, front_ccw, cull)
    vmap = {}
    for (px, py), col in vc.items():
        fx = _f32(px + 0.5)
        fy = _f32(py + 0.5)
        _t = _f32(_f32(fx * 0.5) + _f32(fy * 0.25))
        vmap[(px, py)] = _f32(_t + col[2])          # + vcol.b
    out = {}
    for (px, py), v in vmap.items():
        if (px & 1):
            continue                                # demoted helper
        _nx = vmap.get((px + 1, py))
        if _nx is None:
            continue
        _dxf = _f32(_nx - v)                        # dFdxFine x-pair
        _col = vc[(px, py)]
        out[(px, py)] = _u8pack((_dxf, v, _col[1], 1.0))
    return out


def gfx_pcoord_pixels(PTS, size, sc, cw, ch):
    """lgpt largePoints PointCoord oracle — per covered fragment pixel the
    FS reads gl_PointCoord {s,t} = 0.5 + (fragCenter - pointCenter)/size
    per axis (CTS vktShaderRenderBuiltinVarTests.cpp).  Mirror the RTL:
    num = frag*256 + 128 - pointCenter16.8 (exact int, 1/256-px units),
    K = 1/(256*size) f32, coord = FMADD(I2F(num), K, 0.5).  Each PTS entry
    is a (vx_b, vy_b) RG8 vertex byte pair mapped through the same fbx/fby
    -> _f2i_rne 16.8 window transform the is_lgpt coverage model uses, and
    the square footprint is f_pt_lo(v, size) = (v - 128*size + 128) >> 8.
    Overlapping points resolve last-drawn-wins (dict overwrite in vertex
    order).  -> {(px,py): packed RGBA8 word} with o_color=vec4(s,t,0,1)."""
    fma = getattr(math, 'fma', lambda a, b, c: a * b + c)
    scx, scy, scw, sch = sc
    x_lo, x_hi = max(scx, 0), min(scx + scw, cw)
    y_lo, y_hi = max(scy, 0), min(scy + sch, ch)
    K = _f32(1.0 / _f32(float(256 * size)))        # 1/(256*size), f32
    half = _f32(0.5)
    out = {}
    for vx_b, vy_b in PTS:
        fbx = _f32(((1.998 * vx_b / 255.0 - 0.999) + 1.0) * 0.5 * cw)
        fby = _f32(((1.998 * vy_b / 255.0 - 0.999) + 1.0) * 0.5 * ch)
        wx = _f2i_rne(_f32(fbx * 256.0))
        wy = _f2i_rne(_f32(fby * 256.0))
        px0 = (wx - 128 * size + 128) >> 8
        py0 = (wy - 128 * size + 128) >> 8
        for px in range(px0, px0 + size):
            if not (x_lo <= px < x_hi):
                continue
            nx = px * 256 + 128 - wx
            s = _f32(fma(_f32(float(nx)), K, half))
            for py in range(py0, py0 + size):
                if not (y_lo <= py < y_hi):
                    continue
                ny = py * 256 + 128 - wy
                t = _f32(fma(_f32(float(ny)), K, half))
                out[(px, py)] = _u8pack((s, t, 0.0, 1.0))
    return out


def load_shvec(name):
    """Parse sh_vectors/<name>.{hex,exp} into a compute-session vec.

    Returns {spv, gx, gy, gz, push, binds, inits, outs} where binds is
    a list of {binding, size} and outs a list (in binding order) of
    {ap_off_words, model, oracle, cls, size} for the is_out bindings.
    Commit-fault modules carry commit_fault != 0 and no outputs."""
    shv = REPO / 'verif' / 'tb' / 'apu' / 'sh_vectors'
    hw = [int(l, 16) for l in
          (shv / (name + '.hex')).read_text().split()]
    ew = [int(l, 16) for l in
          (shv / (name + '.exp')).read_text().split()]
    n_spv, n_bind, n_push = hw[0], hw[1], hw[2]
    gx, gy, gz = hw[3], hw[4], hw[5]
    # G3b-iii DispatchBase (flags bit4): {gbx,gby,gbz} sit between the
    # tag word and the module; vkCmdDispatchBase in the session must
    # carry the same base for the oracle image to line up
    wb = (0, 0, 0)
    i = 8
    if hw[6] & 0x10:
        wb = tuple(hw[i:i + 3])
        i += 3
    spv = hw[i:i + n_spv]
    i += n_spv
    binds = []
    for _ in range(n_bind):
        # §12.3 F5: 5-word entries {set,binding,size,addr,aux}
        st_, bd, sz, _ma, ax = hw[i:i + 5]
        i += 5
        b = {'set': st_, 'binding': bd, 'size': sz,
             'idx': ax & 0xFF, 'dyn': (ax >> 8) & 1,
             'kind': (ax >> 16) & 0xFF}
        if ax & (1 << 24):
            # §12.3 C/5b: image/sampler binds carry the record's
            # bytes 10..27 as five meta words — {w,h}, {fmt, mdim,
            # layers}, swizzle, sampler w0, sampler w1
            hw_, mlf, swz, s0, s1 = hw[i:i + 5]
            i += 5
            b['img'] = {'w': hw_ & 0xFFFF, 'h': (hw_ >> 16) & 0xFFFF,
                        'fmt': mlf & 0xFF, 'mips': (mlf >> 8) & 0xF,
                        'dim': (mlf >> 12) & 7,
                        'layers': (mlf >> 16) & 0xFFFF,
                        'swz': swz, 's0': s0, 's1': s1}
        binds.append(b)
    push = hw[i:i + n_push]
    i += n_push
    dyn_off = []
    nd = hw[i]
    i += 1
    for _ in range(nd):
        dyn_off.append({'set': hw[i], 'ord': hw[i + 1],
                        'off': hw[i + 2]})
        i += 3
    inits = []
    for b in binds:
        inits.append(hw[i:i + b['size'] // 4])
        i += b['size'] // 4
    commit_fault = ew[0]
    n_b2 = ew[4]
    j = 5
    ebinds = []
    for _ in range(n_b2):
        bd, sz, _ma, iso = ew[j:j + 4]
        j += 4
        ebinds.append({'binding': bd, 'size': sz, 'is_out': iso})
    outs = []
    if not commit_fault:
        oi = [k for k, b in enumerate(ebinds) if b['is_out']]
        oracle, model_w, cls = [], [], []
        for k in oi:
            oracle.append(ew[j:j + ebinds[k]['size'] // 4])
            j += ebinds[k]['size'] // 4
        for k in oi:
            model_w.append(ew[j:j + ebinds[k]['size'] // 4])
            j += ebinds[k]['size'] // 4
        for k in oi:
            cls.append(ew[j:j + ebinds[k]['size'] // 4])
            j += ebinds[k]['size'] // 4
        for n, k in enumerate(oi):
            outs.append({'bind_idx': k, 'size': ebinds[k]['size'],
                         'oracle': oracle[n], 'model': model_w[n],
                         'cls': cls[n]})
    return {'name': name, 'src': name, 'spv': spv, 'gx': gx, 'gy': gy,
            'gz': gz, 'wb': wb, 'push': push, 'binds': binds,
            'inits': inits, 'dyn_off': dyn_off, 'ebinds': ebinds,
            'outs': outs, 'commit_fault': commit_fault}


def robust_zero_outs(vec, variant):
    """DI-L2 robust-zero readback for element-level descriptor failures.

    descoob/updoob/badfmt/viewoob complete rather than device-lose: the
    failed VkWriteDescriptorSet element stores an all-zero elok=0 record,
    so the shader's access robust-faults (loads read 0 / stores dropped).
    The shvec .exp oracle was computed against VALID descriptors, so
    recompute spirv_model with the variant's bad element marked elok=0 and
    read each declared output binding's final memory image — matching the
    RTL's robust-zero result (a dropped store leaves the init image)."""
    bad_i = {'descoob': 1, 'updoob': 0, 'badfmt': 0, 'viewoob': 0}.get(
        variant)
    if bad_i is None or vec.get('src') is None:
        return None
    hw = [int(l, 16) for l in
          (REPO / 'verif' / 'tb' / 'apu' / 'sh_vectors' /
           (vec['src'] + '.hex')).read_text().split()]
    cm = spirv_model.Model(list(hw))
    bb = vec['binds'][bad_i]
    row = cm.drows.get((bb['set'], bb['binding']))
    key = None if row is None else (bb['set'], row['off32'] + bb['idx'])
    rec = None if key is None else cm.drecs.get(key)
    if rec is None:
        return None
    cm.drecs[key] = (rec[0], rec[1], rec[2], rec[3] & ~1, rec[4])
    cm.run()
    # map each declared output binding to its spirv_model bind by
    # (set,binding) — the .exp ebind index need not equal cm.binds'
    cmb = {(b[0], b[1]): b for b in cm.binds}
    res = []
    for o in vec['outs']:
        k = o['bind_idx']
        vb = vec['binds'][k]
        mb = cmb.get((vb['set'], vb['binding']))
        if mb is None:
            return None
        nw = o['size'] // 4
        res.append({'bind_idx': k, 'size': o['size'],
                    'model': [cm.mem.get((mb[3] >> 2) + j, 0)
                              for j in range(nw)],
                    'oracle': [cm.mem.get((mb[3] >> 2) + j, 0)
                               for j in range(nw)],
                    'cls': list(o['cls'])})
    return res


def build_transport(model, asm, sim, rep_sim, enc, gen, rng,
                    vec=None, variant='', carry=None, gfx=None,
                    obj_slots=None):
    """Build the §6b guest-script tape + .exp records.

    Returns (tape_words, exp_records, doc).  The tape is a self-
    delimiting op stream; .exp records are fixed 8-word expectations
    consumed in order by the TB.  See g6lc_apu_vn_tables.md for the
    op/record formats.

    `carry` threads cross-session device state for the CVA6 probe
    (3d-d): the probe plays sm5_transport then the compute session on
    ONE device, so ObjTab slot generations from the first session still
    stand.  carry['gens'] seeds fm.gens on entry and receives them back
    on return; the record {gen,slot} words then match the hardware
    (vgtop/vgsys run each session on a fresh DUT — no carry)."""
    _check_uapi()
    KIND_VIRTIO_CTX = _pkg_kind('APU_VIRTIO_CTX')
    KIND_BLOB_SHMEM = _pkg_kind('APU_BLOB_SHMEM')
    SPV_SESSION = spv_words('bufcopy')
    SPV_SESSION_B = len(SPV_SESSION) * 4
    tm = TransportModel(model, asm, sim, rep_sim)
    tm.rep_log = []
    fm = FrontModel(model, asm, slots=obj_slots)
    refill = gfx == 'ue_gpos_interlock_refill_1'
    late_write = gfx == 'ue_gpos_interlock_write_1'
    recovery = late_write or gfx == 'ue_gpos_interlock_recover_1'
    is_interlock = recovery or refill or gfx == 'ue_gpos_interlock_1'
    fm.ordered_quads = is_interlock
    if carry is not None:
        if carry.get('gens') is not None:
            fm.gens = list(carry['gens'])
        if carry.get('freestk') is not None:
            fm.freestk = list(carry['freestk'])
            fm.bump = carry['bump']
    # §7b/5a-ii: device-memory page allocations share the aperture
    # allocator with vgctl blobs (one g6lc_apu_vgpages instance)
    fm.ap = tm
    for t in model.reg.type_table.values():
        if t.category == vkxml.VkType.HANDLE:
            KIND[t.name] = model.kind(t.name)
    ses = {'T': {n: i['type_id'] for n, i in model.cmd_info.items()}}
    capset = list(model.capset_words())
    supported = {t.name: t for t in
                 model.gen.supported_types[vkxml.VkType.COMMAND]}

    tape = []
    exp = []
    doc = {'steps': [], 'log': []}
    log = doc['log']

    def W(*ws):
        tape.extend(ws)

    def rec(k, *v):
        exp.append([k] + list(v) + [0] * (7 - len(v)))

    def note(msg):
        doc['steps'].append(msg)

    def memw(addr, words):
        W(TP_MEMW, len(words), addr & 0xFFFFFFFF,
          (addr >> 32) & 0xFFFFFFFF, *words)
        for i, w in enumerate(words):
            tm.gmem[(addr >> 2) + i] = w

    def apw(off, words):
        W(TP_APW, len(words), off & 0xFFFFFFFF, (off >> 32) & 0xFFFFFFFF,
          *words)
        for i, w in enumerate(words):
            tm.ap[(off >> 2) + i] = w

    resp_n = [0]

    def chain(descs, flags, fence, ctx, ridx, exp_type, exp_body, used):
        W(TP_CHAIN, len(descs))
        for (a, l, wr) in descs:
            W(a & 0xFFFFFFFF, (a >> 32) & 0xFFFFFFFF, l, wr)
        W(flags, fence & 0xFFFFFFFF, (fence >> 32) & 0xFFFFFFFF,
          ctx, ridx)
        rec(EK_RESP, used, exp_type, len(exp_body))
        for w_ in exp_body:
            rec(EK_BODY, w_)
        if flags & VG_FLAG_FENCE:
            rec(EK_FENCE, fence & 0xFFFFFFFF,
                (fence >> 32) & 0xFFFFFFFF, ridx)

    def submit(ty, body, ctx=0, fence=0, ridx=0,
               exp_type=VG_RESP_NODATA, exp_body=None, payload=None,
               used_override=None):
        """One control-queue request.  Response = 6-word hdr + body."""
        exp_body = exp_body or []
        req = vg_hdr(ty, VG_FLAG_FENCE if fence else 0, fence, ctx, ridx)
        req += body
        if payload:
            req += payload
        memw(GREQ, req)
        resp_addr = GRESP + resp_n[0] * 0x100
        resp_n[0] += 1
        resp_words = 6 + len(exp_body)
        used = (len(req) * 4 + resp_words * 4 if used_override is None
                else used_override)
        chain([(GREQ, len(req) * 4, 0), (resp_addr, resp_words * 4, 1)],
              VG_FLAG_FENCE if fence else 0, fence, ctx, ridx,
              exp_type, exp_body, used)
        if exp_type == VG_RESP_NODATA:
            # §12.3 3d-d: vgctl's ctx/blob ObjTab entries — mirrored so
            # {gen,slot} record handles match the device's slot map
            if ty == VG_CTX_CREATE:
                st, _h, s = fm.alloc(VG_CTX_TAG | ctx, KIND_VIRTIO_CTX, 0)
                assert st == 'OK', st
                fm.ent[s]['ctx'] = ctx
            elif ty == VG_RESOURCE_CREATE_BLOB:
                st, _h, s = fm.alloc(VG_ID_TAG | body[0],
                                     KIND_BLOB_SHMEM, 0)
                assert st == 'OK', st
                fm.ent[s]['ctx'] = 0
            elif ty == VG_RESOURCE_UNREF:
                st, _s = fm.retire(VG_ID_TAG | body[0], KIND_BLOB_SHMEM)
                assert st == 'OK', st

    def vka(name, **args):
        a = gen.gen_command(name)
        a.update(args)
        if model.cmd_info[name]['act']['flags'] & 1:
            a['_flags'] = 1
        return enc.command(supported[name], a), a

    def vk(name, **args):
        return vka(name, **args)[0]

    # ---- ring guest-side ops -------------------------------------------------
    def ring_bind_guest(slot):
        r = tm.rings[slot]
        r['cur'] = 0
        r['blob_byte'] = tm.blobs[r['rid']]['base_w'] << 2

    def ring_put(r, words):
        cur = r['cur']
        off = cur & (r['buf_size'] - 1)
        blob_off = (r['buf_base_w'] << 2) + off
        n = len(words) * 4
        if off + n <= r['buf_size']:
            apw(blob_off, words)
        else:
            s = (r['buf_size'] - off) // 4
            apw(blob_off, words[:s])
            apw(r['buf_base_w'] << 2, words[s:])
        r['cur'] = (cur + n) & 0xFFFFFFFF

    def tail_store(r):
        apw(r['tail_base_w'] << 2, [r['cur'] & 0xFFFFFFFF])

    def check_status(slot):
        r = tm.rings[slot]
        W(TP_CHECK, CK_STATUS, slot, 0)
        rec(EK_STATUS, slot, tm.ap[r['status_base_w']])

    def check_live():
        # ctx/blob ObjTab entries are real fm ents since §12.3 3d-d
        W(TP_CHECK, CK_LIVE, 0, 0)
        rec(EK_LIVE, fm.live_cnt)
        rec(EK_PAGES, sum(tm.ap_pages))

    def check_extra(slot, off):
        r = tm.rings[slot]
        W(TP_CHECK, CK_EXTRA, slot, off)
        rec(EK_EXTRA, slot, off,
            tm.ap[r['extra_base_w'] + (off >> 2)])

    def wait_head(slot):
        r = tm.rings[slot]
        W(TP_WAIT_HEAD, slot, r['head_base_w'] << 2, r['head'], 400000)
        rec(EK_HEAD, slot, r['head'])

    def wait_status(slot, mask, want):
        r = tm.rings[slot]
        W(TP_WAIT_IDLE, slot, r['status_base_w'] << 2, mask, want,
          400000)
        rec(EK_STATUS, slot, tm.ap[r['status_base_w']])

    def wait_idle(slot, want):
        wait_status(slot, RING_IDLE, want)

    def delay(cycles):
        W(TP_DELAY, cycles)
        for rr in tm.rings:
            if rr is None or rr['fatal']:
                continue
            rr['idle_count'] += cycles
            if rr['idle_count'] >= rr['idle_to']:
                tm.ap[rr['status_base_w']] |= RING_IDLE

    def flush_replies():
        for off, rep in tm.rep_log:
            W(TP_CHECK, CK_REPLY, len(rep), off)
            for i, w in enumerate(rep):
                rec(EK_REPLY, i, w)
        tm.rep_log.clear()

    def execbuf(words, ctx=CTX_ID, fence=0):
        """SUBMIT_3D a command stream; the model executes it now."""
        submit(VG_SUBMIT_3D, [len(words) * 4, 0], ctx=ctx, fence=fence,
               exp_type=VG_RESP_NODATA, payload=words)
        base = GREQ + 8 * 4

        def get(o, n, b=base):
            return tm.gmem_slice(b + o * 4, n * 4)
        _c, fatal = tm.exec_stream(get, len(words) * 4, fm, ses, log, ctx)
        return fatal

    # ------------------------------------------------------------------ #
    # Phase A: control-queue init (Mesa virtgpu_init order)                 #
    # ------------------------------------------------------------------ #
    note('A1 GET_CAPSET_INFO idx 0')
    submit(VG_GET_CAPSET_INFO, [0, 0], exp_type=VG_RESP_CAPSET_INFO,
           exp_body=[VG_CAPSET_VENUS, 1, len(capset) * 4, 0])

    note('A2 GET_CAPSET id 4')
    submit(VG_GET_CAPSET, [VG_CAPSET_VENUS, 0],
           exp_type=VG_RESP_CAPSET, exp_body=capset)

    note('A3 CTX_CREATE ctx=4 context_init=4 name=librecore-vn')
    nmb = b'librecore-vn\x00'
    nb = list(nmb) + [0] * (64 - len(nmb))
    name_words = [nb[4 * i] | (nb[4 * i + 1] << 8) | (nb[4 * i + 2] << 16)
                  | (nb[4 * i + 3] << 24) for i in range(16)]
    tm.ctxs[CTX_ID] = {'id': CTX_ID}
    fm.ctx = CTX_ID
    submit(VG_CTX_CREATE, [len(nmb) - 1, VG_CAPSET_VENUS] + name_words,
           ctx=CTX_ID, exp_type=VG_RESP_NODATA)

    def create_blob(rid, size, ctx=CTX_ID):
        # §12.3 F9/F5: blob-owned backing is LAZY — every MAPPABLE blob
        # is MAP_BLOB'd into the guest window right after create, so an
        # extent taken here would only hold a private/guest page until
        # freed again (Mesa's 8 MiB cs pool cannot fit an 8 MiB private
        # arena even empty).  bind_offset 0 = nothing allocated.
        tm.blobs[rid] = {'base_w': 0,
                         'size': size,
                         'mapped': False, 'ctx': ctx,
                         'mem_backed': False, 'mem_id': 0}
        submit(VG_RESOURCE_CREATE_BLOB,
               [rid, VG_BLOB_HOST3D, VG_BLOB_MAPPABLE, 0, 0, 0,
                size & 0xFFFFFFFF, (size >> 32) & 0xFFFFFFFF],
               ctx=ctx, exp_type=VG_RESP_NODATA)

    def create_blob_mem(rid, size, mem_id, ctx=CTX_ID):
        """§7b/5a-ii: blob_id != 0 -> the resource maps onto the
        VkDeviceMemory aperture extent.  Returns the expected base."""
        mst, _ms, me = fm.resolve(mem_id, KIND['VkDeviceMemory'])
        body = [rid, VG_BLOB_HOST3D, VG_BLOB_MAPPABLE, 0,
                mem_id & 0xFFFFFFFF, (mem_id >> 32) & 0xFFFFFFFF,
                size & 0xFFFFFFFF, (size >> 32) & 0xFFFFFFFF]
        if mst != 'OK':
            submit(VG_RESOURCE_CREATE_BLOB, body, ctx=ctx,
                   exp_type=VG_ERR_RESOURCE)
            return None
        # the guest kernel rounds the BO to its page size; the truthful
        # bound is the memory's page-granular extent (vgctl StMemCpl)
        ext_sz = (me['size'] + VGP_PAGE - 1) & ~(VGP_PAGE - 1)
        if size > ext_sz:
            submit(VG_RESOURCE_CREATE_BLOB, body, ctx=CTX_ID,
                   exp_type=VG_ERR_PARAM)
            return None
        base_b = (me['aux'] >> 32) & 0xFFFFFFFF
        # §12.3 C: a lazy type-1 memory has no aperture extent yet —
        # the blob binds at 0 until MAP_BLOB relocates it
        base_w = 0 if base_b == UNBACKED else base_b >> 2
        tm.blobs[rid] = {'base_w': base_w, 'size': me['size'],
                         'mapped': False, 'ctx': ctx,
                         'mem_backed': True, 'mem_id': mem_id}
        submit(VG_RESOURCE_CREATE_BLOB, body, ctx=ctx,
               exp_type=VG_RESP_NODATA)
        return base_b

    def guest_fit(size):
        """Model of the kernel's shm drm_mm: first fit inside the
        guest-visible window (the private arena is never returned)."""
        pages = (size + VGP_PAGE - 1) // VGP_PAGE
        run = 0
        for i in range(VGP_GUEST_PAGES):
            run = 0 if tm.ap_pages[i] else run + 1
            if run == pages:
                return (i - pages + 1) * VGP_PAGE
        raise AssertionError('guest window exhausted')

    def map_blob(rid, offset=None, ctx=CTX_ID, expect_err=None):
        """MAP_BLOB: the caller (guest kernel) dictates the window
        offset.  offset=None models drm_mm first fit inside the guest
        window.  The device frees the old extent (a private base after
        F9) and reserves the new one; a memory-backed blob re-bases its
        VkDeviceMemory (SETAUXHI).  resp_body[1] reports the kernel
        offset.  Returns the mapped byte base.

        §12.3 3d-d: a memory still on a bind-time DEVBACKED extent is
        relocated instead — the RTL holds submissions, drains the
        engines (a no-op in this serialized model), evicts every other
        DEVBACKED memory whose extent overlaps [K,K+S) via exclusion-
        aware ALLOC_HI, reserves K with ALLOC_AT, word-moves M's
        contents, frees the old extent, publishes K and clears
        DEVBACKED.  Eviction with no room answers ERR_OUT_OF_MEMORY;
        a K conflict after eviction answers ERR_UNSPEC."""
        b = tm.blobs[rid]
        if offset is None:
            offset = guest_fit(b['size'])
        K, S = offset, b['size']
        me = None
        if b.get('mem_backed'):
            st, _s, me = fm.resolve(b['mem_id'],
                                    KIND['VkDeviceMemory'])
            assert st == 'OK'
        if me is not None and (me['aux'] & 1) and \
                ((me['aux'] >> 32) & 0xFFFFFFFF) != UNBACKED:
            # relocation path — the RTL holds submissions and drains
            # the engines before moving pages: an in-flight submission
            # completes HERE (reloc_hold), exactly like a WAIT — pins
            # release and the command buffers return to EXECUTABLE
            # (cmdexec StCbRes)
            for fslot, cbs, lost in fm.outstanding:
                for s, e, _aux in cbs:
                    e['pins'] -= 1
                    e['state'] = (e['state'] & ~0xF) | CB_EXEC
                if fslot >= 0:
                    fm.fence_sig |= 1 << fslot
                    if lost:
                        fm.fence_lost |= 1 << fslot
            fm.outstanding = []
            fm.work_hold = False
            B = (me['aux'] >> 32) & 0xFFFFFFFF
            # squatter sweep: first live DEVBACKED DEVICE_MEMORY != M
            # whose extent overlaps [K,K+S), rescanned per eviction
            while True:
                sq = None
                for e in fm.ent:
                    if e is None or e is me or \
                            e['kind'] != KIND['VkDeviceMemory'] or \
                            not (e['aux'] & 1):
                        continue
                    sb = (e['aux'] >> 32) & 0xFFFFFFFF
                    if sb != UNBACKED and \
                            sb < K + S and K < sb + e['size']:
                        sq = e
                        break
                if sq is None:
                    break
                sb = (sq['aux'] >> 32) & 0xFFFFFFFF
                nw = tm.ap_alloc_hi(sq['size'], (K, K + S))
                if nw < 0:
                    # no room to evict: the map fails, M and X stay
                    submit(VG_MAP_BLOB, [rid, 0, K & 0xFFFFFFFF,
                                         (K >> 32) & 0xFFFFFFFF],
                           ctx=ctx, exp_type=expect_err or VG_ERR_OOM)
                    return None
                nb_b = nw * 4
                tm.ap_move(sb, nb_b, sq['size'])
                tm.ap_free(sb >> 2, sq['size'])
                fm.setauxhi(sq['id'], nb_b)   # X stays DEVBACKED
            if tm.ap_alloc_at(K, S) < 0:
                # kernel offset inside M's own extent (or another
                # kernel-placed range): honest refusal
                submit(VG_MAP_BLOB, [rid, 0, K & 0xFFFFFFFF,
                                     (K >> 32) & 0xFFFFFFFF],
                       ctx=ctx, exp_type=expect_err or VG_ERR_UNSPEC)
                return None
            tm.ap_move(B, K, S)
            tm.ap_free(B >> 2, S)
            b['base_w'] = K >> 2
            fm.setauxhi(b['mem_id'], K)
            fm.setaux(b['mem_id'], 1, 0)      # clear DEVBACKED
            b['mapped'] = True
            submit(VG_MAP_BLOB, [rid, 0, K & 0xFFFFFFFF,
                                 (K >> 32) & 0xFFFFFFFF], ctx=ctx,
                   exp_type=VG_RESP_MAP_INFO,
                   exp_body=[VG_MAP_WC, K & 0xFFFFFFFF])
            return K
        # lazy create: an unmapped blob-owned resource holds no extent;
        # a memory-backed blob frees the memory's current extent unless
        # it is still unbacked (§12.3 C — nothing was ever allocated)
        if b['mapped'] or (b.get('mem_backed') and
                           (me['aux'] >> 32)
                           & 0xFFFFFFFF != UNBACKED):
            tm.ap_free(b['base_w'], b['size'])
        nb = tm.ap_alloc_at(offset, b['size'])
        if nb < 0:
            assert expect_err is not None, \
                'map_blob offset %#x busy' % offset
            submit(VG_MAP_BLOB, [rid, 0, offset & 0xFFFFFFFF,
                                 (offset >> 32) & 0xFFFFFFFF], ctx=ctx,
                   exp_type=expect_err)
            return None
        b['base_w'] = nb >> 2
        if me is not None:
            fm.setauxhi(b['mem_id'], offset)
        b['mapped'] = True
        submit(VG_MAP_BLOB, [rid, 0, offset & 0xFFFFFFFF,
                             (offset >> 32) & 0xFFFFFFFF], ctx=ctx,
               exp_type=VG_RESP_MAP_INFO,
               exp_body=[VG_MAP_WC, offset & 0xFFFFFFFF])
        return offset

    note('A4 blobs: ring0 4288, reply 16KiB, ring1 4544(+extra), exec 4KiB')
    # compute sessions carry whole SPIR-V modules in one command; the
    # ring buffer must hold them (8 KiB > 6.3 KiB for math450)
    ring0_sz = (RING0_SIZE if vec is None and gfx is None
                else RING_BUF_OFF + 8192)
    create_blob(RES_RING0, ring0_sz)
    create_blob(RES_REPLY, REPLY_SIZE)
    create_blob(RES_RING1, RING1_SIZE)
    create_blob(RES_EXEC, EXEC_SIZE)
    map_blob(RES_RING0)
    map_blob(RES_REPLY)
    map_blob(RES_RING1)
    map_blob(RES_EXEC)

    # A4b: kernel-dictated map offset — the device must relocate the
    # blob's extent to the requested window offset (stock virtio-gpu
    # semantics: drm_mm owns the SHM layout, not the renderer).  The
    # offsets stay below VGP_GUEST_BYTES — the arena above is the
    # device-private region the guest can never map.
    create_blob(RES_RELOC, 65536)
    map_blob(RES_RELOC, offset=0x1700000)
    map_blob(RES_RELOC, offset=0x1600000)   # remap elsewhere

    note('A5 CTX_ATTACH reply blob')
    submit(VG_CTX_ATTACH, [RES_REPLY, 0], ctx=CTX_ID,
           exp_type=VG_RESP_NODATA)

    # guest memsets the ring blobs
    apw(tm.blobs[RES_RING0]['base_w'] << 2, [0] * (ring0_sz // 4))
    apw(tm.blobs[RES_RING1]['base_w'] << 2, [0] * (RING1_SIZE // 4))

    note('A6 SUBMIT_3D[vkCreateRingMESA ring0 + RingMonitorInfo]')
    mon = {'_ty': model.reg.type_table['VkRingMonitorInfoMESA'],
           'sType': 'VK_STRUCTURE_TYPE_RING_MONITOR_INFO_MESA',
           'pNext': [], 'maxReportingPeriodMicroseconds': 1000}
    rc = vk('vkCreateRingMESA', ring=RING0_H,
            pCreateInfo={'_ty': None,
                         'sType': 'VK_STRUCTURE_TYPE_RING_CREATE_INFO_MESA',
                         'pNext': [mon], 'flags': 0,
                         'resourceId': RES_RING0, 'offset': 0,
                         # stock Mesa passes idleTimeout=1ms (1e6 ns);
                         # the RTL saturates it to IDLE_TO_MAX poll rounds
                         'size': ring0_sz, 'idleTimeout': 1_000_000,
                         'headOffset': RING_HEAD_OFF,
                         'tailOffset': RING_TAIL_OFF,
                         'statusOffset': RING_STATUS_OFF,
                         'bufferOffset': RING_BUF_OFF,
                         'bufferSize': ring0_sz - RING_BUF_OFF,
                         'extraOffset': ring0_sz,
                         'extraSize': 0})
    assert not execbuf(rc, fence=0x11), 'ring0 create failed in model'
    r0 = tm.rings[tm.ring_of[(CTX_ID, RING0_H)]]
    ring_bind_guest(r0['slot'])
    tm.rep_cursor = 0
    W(TP_CHECK, CK_STATUS, r0['slot'], 0)
    rec(EK_STATUS, r0['slot'], RING_ALIVE)
    check_live()
    note('ring0 created slot=%d' % r0['slot'])

    note('A6b SUBMIT_3D size=0 (stock Mesa sync-only execbuffer)')
    # Mesa flushes batches via drm_virtgpu_execbuffer submissions whose
    # command payload may be empty (fences/syncobjs only): size word is 0.
    submit(VG_SUBMIT_3D, [0, 0], ctx=CTX_ID, fence=0x12,
           exp_type=VG_RESP_NODATA)

    # ------------------------------------------------------------------ #
    # Phase B'/B'': ring0 command batching — shared by the compute and   #
    # graphics session segments.  `rep_q` collects (name, args) for the  #
    # doc reply_insts; `run_batches` splits a command list into ring     #
    # batches under buf_size with reply-window striding.                 #
    # ------------------------------------------------------------------ #
    rep_q = []
    batch_no = [0]
    seek_used = [False]

    def compile_cmds(session):
        cw = [(n, k) + vka(n, **k) for n, k in session]
        dry = FrontModel(model, asm)
        dry.ctx = fm.ctx
        sized = []
        for (name, kw, w, a) in cw:
            drec = sim.run(w)
            nb = len(dry.step(name, None, w, drec, rep_sim,
                              ses)['rep']) * 4
            sized.append((name, kw, w, a, nb))
        return sized

    def run_batches(sized_list):
        # ring bytes per batch must stay under buf_size or the wrap
        # clobbers undrained commands; the reply preamble (SetReply +
        # conditional Seek) counts toward a replying command's cost
        r = tm.rings[r0['slot']]
        sw4 = len(vk('vkSetReplyCommandStreamMESA',
                     pStream={'_ty': None, 'resourceId': RES_REPLY,
                              'offset': 0, 'size': 0})) * 4
        sk4 = len(vk('vkSeekReplyCommandStreamMESA',
                     position=0)) * 4
        i, n = 0, len(sized_list)
        while i < n:
            batch = []
            bw = 0
            # §12.3 5b: the reply blob must never wrap inside one
            # batch — a wrapped window clobbers a reply the flush
            # has not checked yet.  Project the cursor; a replying
            # command that would wrap starts the next batch (the
            # emit loop's Seek-to-0 then lands it at offset 0).
            rp_proj = tm.rep_cursor
            sk_proj = seek_used[0]
            while i < n:
                name, kw, w, a, nb = sized_list[i]
                cost = len(w) * 4
                replies = bool(
                    model.cmd_info[name]['act']['flags'] & 1)
                if replies:
                    cost += sw4 + sk4
                if batch and bw + cost > r['buf_size'] - 128:
                    break
                if replies and batch:
                    stw = max(512, (nb + 63) & ~63)
                    if not sk_proj and batch_no[0] >= 1:
                        stw += 64
                    if rp_proj + stw > REPLY_SIZE:
                        break
                batch.append(sized_list[i])
                bw += cost
                if replies:
                    stw = max(512, (nb + 63) & ~63)
                    if not sk_proj and batch_no[0] >= 1:
                        stw += 64
                        sk_proj = True
                    if rp_proj + stw > REPLY_SIZE:
                        rp_proj = 0
                    rp_proj += stw
                i += 1
            if batch_no[0] >= 1:
                delay(IDLE_TO * 2)
                wait_idle(r['slot'], RING_IDLE)
            for (name, kw, w, a, nb) in batch:
                replies = bool(model.cmd_info[name]['act']['flags']
                               & 1)
                if replies:
                    rep_q.append((name, a))
                    stride = max(512, (nb + 63) & ~63)
                    if not seek_used[0] and batch_no[0] >= 1:
                        stride += 64
                    rp = tm.rep_cursor
                    if rp + stride > REPLY_SIZE:
                        ring_put(r, vk(
                            'vkSeekReplyCommandStreamMESA',
                            position=0))
                        tm.rep_cursor = rp = 0
                    ring_put(r, vk(
                        'vkSetReplyCommandStreamMESA',
                        pStream={'_ty': None,
                                 'resourceId': RES_REPLY,
                                 'offset': rp,
                                 'size': REPLY_SIZE - rp}))
                    if not seek_used[0] and batch_no[0] >= 1:
                        ring_put(r, vk(
                            'vkSeekReplyCommandStreamMESA',
                            position=64))
                        seek_used[0] = True
                ring_put(r, w)
                if replies:
                    tm.rep_cursor += stride
            tail_store(r)
            if batch_no[0] >= 1:
                nf = vk('vkNotifyRingMESA', ring=r['handle'],
                        seqno=r['cur'], flags=0)
                execbuf(nf, ctx=r['ctx'])
            tm.drain_ring(r, fm, ses, log)
            wait_head(r['slot'])
            flush_replies()
            batch_no[0] += 1

    # ------------------------------------------------------------------ #
    # Phase B': §7b/5a-ii compute session (vec = load_shvec record)        #
    # Three segments through ring0: (A) init through fence create, (B)    #
    # QueueSubmit + waits, (C) reverse-order teardown.  Buffer init data  #
    # goes into the aperture at each memory-backed blob's mapped offset   #
    # between A and B; output readback uses CK_APR/EK_APRCHK gate         #
    # records between B and C.                                            #
    # ------------------------------------------------------------------ #
    if vec is not None:
        def st(tyname, **kw):
            a = gen.gen_struct(model.reg.type_table[tyname])
            a.update(kw)
            return a

        V = {k: 0x4000_0000_1000 + i * 0x1000_0001 for i, k in enumerate(
            ('inst', 'pd', 'dev', 'queue', 'sm', 'dsl', 'pl', 'pipe',
             'dp', 'ds', 'cp', 'cb', 'fen'))}
        n_bind = len(vec['binds'])
        bufs = [0x5000_0000_1000 + i * 0x1000_0001
                for i in range(n_bind)]
        mems = [0x6000_0000_1000 + i * 0x1000_0001
                for i in range(n_bind)]
        RES_BLOB0 = 200                 # memory-blob resource ids
        # §12.3 3d-d arms: the target bind takes a lazy type-1
        # (host-visible) memory that the bind backs on a device-chosen
        # extent (ALLOC_HI + DEVBACKED).  defer_i = the bind whose
        # kernel MAP_BLOB lands late — at the variant's own point —
        # instead of in the usual pre-submit blob loop (-1: none).
        # rb_mapafter/evict*/reloc_hold ride the last (output) bind;
        # ubo_bindfirst rides the input bind.
        defer_i = (0 if variant in ('ubo_bindfirst', 'bind_full')
                   else n_bind - 1 if variant in (
                       'rb_mapafter', 'evict', 'reloc_hold',
                       'evict_full') else -1)
        # §12.3 3d-d guest repro: defer2 puts BOTH record-bearing
        # memories on bind-time DEVBACKED extents — the input maps
        # after the descriptor update (the ubo_bindfirst point), the
        # output after the fence (the rb_mapafter point) — the vkmem
        # bind->update->map->dispatch arm
        defer_s = {defer_i} if defer_i >= 0 else set()
        if variant == 'defer2':
            defer_s = {0, n_bind - 1}
        t1i = ({0} if variant in ('unbacked', 'ubo_bindfirst',
                                  'bind_full')
               else set(defer_s))
        RES_EVICT = RES_BLOB0 + 16      # evict*: squatter B's blob
        RES_F = RES_BLOB0 + 17          # rb_mapafter: FillBuffer blob
        RES_FILL = RES_BLOB0 + 24       # evict_full: fill blobs +i
        RB_FILL_W = 0xCAFE_F00D
        if variant in ('rb_mapafter', 'evict', 'reloc_hold',
                       'evict_full', 'ubo_bindfirst', 'stale_mem',
                       'defer2'):
            assert not any('img' in b for b in vec['binds']), \
                '%s wants a buffer-only shvec' % variant
        # §12.3 C/5b: image binds mint VkImage + view (+ sampler for
        # combined) plus a per-bind upload-staging buffer (feeds
        # vkCmdCopyBufferToImage) and a readback buffer (target of
        # vkCmdCopyImageToBuffer).  The device image layout IS the
        # upload staging byte order: pitch-padded rows, layer-major
        # mip tail; the readback packs rows (rowLen=0).
        imgs, views, smps = {}, {}, {}
        stage_i, rb_i = {}, {}
        _v2d, _bpp = img_fmt_tables(model)
        d2vk = {d: v for v, d in enumerate(_v2d) if d != 0xFF}

        def f32b(f):
            return struct.unpack('<I', struct.pack('<f', f))[0]

        first_img_i = next((i for i, b in enumerate(vec['binds'])
                            if 'img' in b), -1)

        def img_layb(im):
            # MSAA: im['smp']=log2(samples) (absent => single-sample).
            # The per-array-layer stride is samples*plane = plane<<smp,
            # matching vnfront imw_lstride_w = imw_lay_q<<imw_smp_q.
            # Per-sample row addressing inside a layer is the MSAA
            # pixel-data phase (AGENTS-todo); footprint/layer offsets
            # are correct here.
            return img_layer_bytes(model, im['w'], im['h'],
                                   im['fmt'], im['mips']) << \
                im.get('smp', 0)

        def img_foot(b):
            return img_layb(b['img']) * b['img']['layers']

        def img_regions(b, pack=0):
            """per-(mip,layer) VkBufferImageCopy regions; pack=0 keeps
            the device pitch in the buffer (upload staging IS the
            device image), pack=1 packs rows w*bpp (readback)."""
            im = b['img']
            layb = img_layb(im)
            bpp_ = _bpp[im['fmt']]
            # depth formats transfer on the DEPTH aspect (the xfer
            # engine accepts colour(1)/depth(2) on single-plane images)
            asp_ = 2 if im['fmt'] in (12, 13) else 1
            # mips==1: every layer's slice is contiguous in the buffer
            # (device layout layer stride = layb; packed stride =
            # w*h*bpp), so ONE region with imageSubresource.layerCount
            # covers the whole array — keeps the wire command small
            # enough for the ring buffer when layers is large (§10.1
            # 2048-layer images would otherwise emit one region/layer).
            if im['mips'] == 1:
                wm, hm = img_mdim(im['w'], 0), img_mdim(im['h'], 0)
                pt = (wm * bpp_ + 63) & ~63
                return [dict(
                    bufferOffset=0,
                    bufferRowLength=0 if pack else pt // bpp_,
                    bufferImageHeight=0 if pack else hm,
                    sub=(asp_, 0, 0, im['layers']), ext=(wm, hm, 1))]
            regs = []
            off = 0
            boff = 0
            for m in range(im['mips']):
                wm, hm = img_mdim(im['w'], m), img_mdim(im['h'], m)
                pt = (wm * bpp_ + 63) & ~63
                for l in range(im['layers']):
                    regs.append(dict(
                        bufferOffset=(boff if pack
                                      else l * layb + off),
                        bufferRowLength=0 if pack else pt // bpp_,
                        bufferImageHeight=0 if pack else hm,
                        sub=(asp_, m, l, 1), ext=(wm, hm, 1)))
                    boff += hm * wm * bpp_
                off += pt * hm
            return regs

        def img_pack(words, im):
            """device-layout bytes -> the CopyImageToBuffer packed-row
            order (mip-major, layer inner, w*bpp rows)."""
            bpp_ = _bpp[im['fmt']]
            layb = img_layb(im)
            out = []
            off = 0
            for m in range(im['mips']):
                wm, hm = img_mdim(im['w'], m), img_mdim(im['h'], m)
                pt = (wm * bpp_ + 63) & ~63
                assert (wm * bpp_) % 4 == 0
                for l in range(im['layers']):
                    for r in range(hm):
                        s = l * layb + off + r * pt
                        out += words[s // 4:s // 4 + (wm * bpp_) // 4]
                off += pt * hm
            return out

        # §12.3 C/5b-r2: the clear_* variants mint one transfer-only
        # image (never descriptor-bound) plus upload-staging and
        # readback buffers; the cbuf runs B2I -> ClearColorImage ->
        # I2B and the gates read back both the device footprint and
        # the packed buffer.  clear_oob submits one record whose three
        # ranges each violate a subresource rule -> DEVICE_LOST, and
        # the footprint gate proves nothing was written.
        clr = CLEAR_SESSIONS.get(variant)
        clr_b = clr_im = None
        cl_img, cl_imem = 0x5100_0000_9000, 0x6000_0000_9000
        cl_sbuf, cl_smem = 0x5000_0000_9000, 0x6000_0000_9001
        cl_rbuf, cl_rmem = 0x5000_0000_9001, 0x6000_0000_9002
        clr_init = []
        if clr is not None:
            did = img_fmt_id(model, clr['vkfmt'])
            assert did != 0xFF, 'clear variant fmt unsupported'
            clr_im = {'w': clr['w'], 'h': clr['h'], 'fmt': did,
                      'mips': clr['mips'], 'layers': clr['layers']}
            clr_b = {'img': clr_im}
            clr_init = [((i * 0x01010101) + 0xA5A5_5A5A) & 0xFFFFFFFF
                        for i in range(img_foot(clr_b) // 4)]

        # §12.3 C/5a-r2: the i2i_* sessions — two transfer-only images
        # (A=cl_img source, B=cl_img2 destination), each with its own
        # upload staging buffer; cl_rbuf reads image B back packed.
        # Pattern A is the clear sessions' init formula, pattern B is
        # its bitwise inverse — every untouched B texel is the guard.
        i2i = variant in ('i2i_copy', 'i2i_copy2', 'i2i_blit',
                          'i2i_blit2')
        i2i_a = i2i_b = i2i_im = None
        i2i_init = i2i_initB = []
        cl_img2, cl_imem2 = 0x5100_0000_9100, 0x6000_0000_9100
        cl_sbuf2, cl_smem2 = 0x5000_0000_9100, 0x6000_0000_9101
        if i2i:
            did = img_fmt_id(model, 37)      # VK_FORMAT_R8G8B8A8_UNORM
            assert did != 0xFF, 'i2i fmt unsupported'
            i2i_im = {'w': 16, 'h': 16, 'fmt': did, 'mips': 1,
                      'layers': 1}
            i2i_a = {'img': i2i_im}
            i2i_b = {'img': i2i_im}
            i2i_init = [((i * 0x01010101) + 0xA5A5_5A5A) & 0xFFFFFFFF
                        for i in range(img_foot(i2i_a) // 4)]
            i2i_initB = [w ^ 0xFFFFFFFF for w in i2i_init]

        # §12.3 C/5a xfer staging image: 128 B of distinctive data
        BIG_XFER_SZ = 0x100001      # T4: dEQP buffer_1048577 size
        BIG_TAIL_W = [(0x5A00_0000 + 0x1111 * i) & 0xFFFFFFFF for i in range(8)]
        XFER_STAGE_W = [(0xA500_0000 + i) & 0xFFFFFFFF
                        for i in range(32)]
        XFER_FILL_W = 0xDEAD_BEEF
        XFER_UPD_W = [(0xC0FF_0000 + i) & 0xFFFFFFFF
                      for i in range(16)]

        # §12.3 C/5a-r2: the *2 promotion variants replay each base
        # transfer command through its VK_KHR_copy_commands2 /
        # maintenance4 wire form — the Info2 wrapper carries the same
        # operands and the *2 region structs add only sType/pNext, so
        # cmdexec resolves identical operands and vgtop must route the
        # promoted ctype to the same xfer engine.
        XFER2_INFO = {
            'vkCmdCopyBuffer': ('vkCmdCopyBuffer2', 'pCopyBufferInfo',
                                'VkCopyBufferInfo2', 'VkBufferCopy',
                                'VkBufferCopy2'),
            'vkCmdCopyBufferToImage': ('vkCmdCopyBufferToImage2',
                                       'pCopyBufferToImageInfo',
                                       'VkCopyBufferToImageInfo2',
                                       'VkBufferImageCopy',
                                       'VkBufferImageCopy2'),
            'vkCmdCopyImageToBuffer': ('vkCmdCopyImageToBuffer2',
                                       'pCopyImageToBufferInfo',
                                       'VkCopyImageToBufferInfo2',
                                       'VkBufferImageCopy',
                                       'VkBufferImageCopy2'),
            'vkCmdCopyImage': ('vkCmdCopyImage2', 'pCopyImageInfo',
                               'VkCopyImageInfo2', 'VkImageCopy',
                               'VkImageCopy2'),
            'vkCmdBlitImage': ('vkCmdBlitImage2', 'pBlitImageInfo',
                               'VkBlitImageInfo2', 'VkImageBlit',
                               'VkImageBlit2'),
        }
        # variants that promote every listed command; xfer_copymix
        # promotes only the pre-dispatch copy (passed explicitly at
        # that emission site) and leaves the readback copy base
        XFER2_PROMOTE = {
            'xfer_copy2': ('vkCmdCopyBuffer',),
            'xfer_oob2': ('vkCmdCopyBuffer',),
            'clear_rgba8_c2': ('vkCmdCopyBufferToImage',
                               'vkCmdCopyImageToBuffer'),
            'i2i_copy2': ('vkCmdCopyImage',),
            'i2i_blit2': ('vkCmdBlitImage',),
        }

        def promote_xfer2(name, args):
            """base (name,args) -> promoted *2 (name,args): the Info2
            struct carries every non-commandBuffer operand and each
            pRegions element is re-st()'d under its *2 type."""
            spec = XFER2_INFO.get(name)
            if spec is None:
                return name, args
            name2, pinfo, it2, rt, rt2 = spec
            info = {k: v for k, v in args.items()
                    if k not in ('commandBuffer', 'pRegions',
                                 'regionCount')}
            info['regionCount'] = args['regionCount']
            info['pRegions'] = [
                st(rt2, **{k: v for k, v in r.items()
                           if k not in ('sType', 'pNext')})
                for r in args['pRegions']]
            return name2, dict(
                commandBuffer=args['commandBuffer'],
                **{pinfo: st(it2, pNext=[], **info)})

        def x2(name, args, yes=None):
            """emit the base or the promoted *2 wire form per variant"""
            if yes is None:
                yes = name in XFER2_PROMOTE.get(variant, ())
            return promote_xfer2(name, args) if yes else (name, args)

        # ---- segment A part 1: device + buffers + memory -------------- #
        seg_a1 = [
            ('vkCreateInstance', dict(pInstance=V['inst'])),
            ('vkEnumeratePhysicalDevices', dict(
                instance=V['inst'], pPhysicalDeviceCount=1,
                pPhysicalDevices=[V['pd']])),
            ('vkCreateDevice', dict(
                physicalDevice=V['pd'],
                pCreateInfo=st(
                    'VkDeviceCreateInfo', queueCreateInfoCount=1,
                    pQueueCreateInfos=[st(
                        'VkDeviceQueueCreateInfo', queueFamilyIndex=0,
                        queueCount=1,
                        pQueuePriorities=[0x3F800000])],
                    pEnabledFeatures=None, enabledExtensionCount=0,
                    ppEnabledExtensionNames=[], enabledLayerCount=0,
                    ppEnabledLayerNames=[]),
                pDevice=V['dev'])),
            ('vkGetDeviceQueue', dict(
                device=V['dev'], queueFamilyIndex=0, queueIndex=0,
                pQueue=V['queue'])),
        ]
        for i, b in enumerate(vec['binds']):
            # bindoob: buffer 0's bind overruns its memory -> the
            # §7b BIND arm refuses it (buffer stays unbound -> the
            # submit-time assembly fails -> DEVICE_LOST)
            boff = b['size'] if variant == 'bindoob' and i == 0 else 0
            if 'img' in b:
                # §12.3 C/5b image bind: VkImage + view (+sampler),
                # eager type-0 memory bound at offset 0
                im = b['img']
                vkfmt = d2vk[im['fmt']]
                if variant == 'badfmt' and i == first_img_i:
                    # §12.3 5b: R64_UINT is outside the format table ->
                    # vkCreateImage answers FORMAT_NOT_SUPPORTED; the
                    # dead handle makes the descriptor element elok=0
                    # (DI-L2) -> texture access robust-faults, the
                    # dispatch completes.
                    # (D32_SFLOAT, then D24_UNORM_S8_UINT filled this
                    # role until G2a and the D24S8 stencil work made
                    # them real formats; BC1_RGB_UNORM_BLOCK held it
                    # until the P3 BC codec LUT gave BC1 a device id.)
                    vkfmt = 110
                usage = (0x3 | (0x4 if b['kind'] in (1, 2) else 0)
                         | (0x8 if b['kind'] == 3 else 0))
                imgs[i] = 0x5100_0000_1000 + i * 0x1000_0001
                views[i] = 0x5200_0000_1000 + i * 0x1000_0001
                seg_a1 += [
                    ('vkCreateImage', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkImageCreateInfo',
                            flags=0, imageType=1, format=vkfmt,
                            extent=st('VkExtent3D', width=im['w'],
                                      height=im['h'], depth=1),
                            mipLevels=im['mips'],
                            arrayLayers=im['layers'],
                            samples=1, tiling=0, usage=usage,
                            sharingMode=0, queueFamilyIndexCount=0,
                            pQueueFamilyIndices=[], initialLayout=0),
                        pImage=imgs[i])),
                    ('vkGetImageMemoryRequirements', dict(
                        device=V['dev'], image=imgs[i],
                        pMemoryRequirements=st(
                            'VkMemoryRequirements'))),
                    ('vkAllocateMemory', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=img_foot(b),
                                         memoryTypeIndex=0, pNext=[]),
                        pMemory=mems[i])),
                    ('vkBindImageMemory', dict(
                        device=V['dev'], image=imgs[i], memory=mems[i],
                        memoryOffset=0)),
                    ('vkCreateImageView', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkImageViewCreateInfo',
                            flags=0, image=imgs[i],
                            viewType=5 if im['dim'] else 1,
                            format=vkfmt,
                            components=st('VkComponentMapping',
                                          r=(im['swz'] >> 0) & 7,
                                          g=(im['swz'] >> 3) & 7,
                                          b=(im['swz'] >> 6) & 7,
                                          a=(im['swz'] >> 9) & 7),
                            subresourceRange=st(
                                'VkImageSubresourceRange', aspectMask=1,
                                baseMipLevel=0,
                                levelCount=(im['mips'] + 1
                                            if variant == 'viewoob'
                                            and i == first_img_i
                                            else im['mips']),
                                baseArrayLayer=0,
                                layerCount=im['layers'])),
                        pView=views[i])),
                ]
                if b['kind'] in (0, 1):
                    s0, s1 = im['s0'], im['s1']
                    bmag = (s1 >> 16) & 0xFF
                    smps[i] = 0x5300_0000_1000 + i * 0x1000_0001
                    seg_a1.append(('vkCreateSampler', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkSamplerCreateInfo',
                            flags=0, magFilter=s0 & 3,
                            minFilter=(s0 >> 2) & 3,
                            mipmapMode=(s0 >> 4) & 1,
                            addressModeU=(s0 >> 5) & 7,
                            addressModeV=(s0 >> 8) & 7,
                            addressModeW=(s0 >> 11) & 7,
                            mipLodBias=f32b(bmag / 16.0
                                            * (-1 if s1 & (1 << 24)
                                               else 1)),
                            anisotropyEnable=0, maxAnisotropy=0,
                            # record word0 [20:17] = {cmpEn, cmpOp}
                            # (vnfront StSamCk); shadow samplers need
                            # the real compare encoding for dref ops
                            compareEnable=(s0 >> 20) & 1,
                            compareOp=(s0 >> 17) & 7,
                            minLod=f32b((s1 & 0xFF) / 16.0),
                            maxLod=f32b(((s1 >> 8) & 0xFF) / 16.0),
                            borderColor=(s0 >> 14) & 7,
                            # §12.3 5b: unnormalized coordinates are
                            # refused with FEATURE_NOT_PRESENT
                            unnormalizedCoordinates=(
                                1 if variant == 'unnorm'
                                and i == first_img_i else 0)),
                        pSampler=smps[i])))
                continue
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=b['size'],
                                   usage=0x20 | 0x02, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=bufs[i])),
                ('vkGetBufferMemoryRequirements', dict(
                    device=V['dev'], buffer=bufs[i],
                    pMemoryRequirements=st('VkMemoryRequirements'))),
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     # §12.3 3d-d: bind_full's alloc is
                                     # a page wider than the guest
                                     # window -> bind ALLOC_HI FULL
                                     allocationSize=(
                                         VGP_GUEST_BYTES + VGP_PAGE
                                         if variant == 'bind_full'
                                         and i == 0 else b['size']),
                                     # type 1 = lazy host-visible —
                                     # backed at bind on a device-
                                     # chosen extent (DEVBACKED);
                                     # unbacked never maps it -> the
                                     # sentinel stands -> DEVICE_LOST
                                     memoryTypeIndex=(
                                         1 if i in t1i else 0),
                                     pNext=[]),
                    pMemory=mems[i])),
                ('vkBindBufferMemory', dict(
                    device=V['dev'], buffer=bufs[i], memory=mems[i],
                    memoryOffset=boff)),
            ]
        if variant == 'pgfull':
            # one alloc bigger than the whole aperture window -> the
            # page allocator reports FULL -> OUT_OF_DEVICE_MEMORY
            seg_a1.append(('vkAllocateMemory', dict(
                device=V['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=AP_WORDS * 4 + 4096,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=0x6000_0000_8000)))
        if variant == 'memsplit':
            # §12.3 C two heaps: a 12 MiB HOST_VISIBLE alloc — larger
            # than the 8 MiB private arena, only possible because
            # type 1 is lazy until MAP_BLOB — plus a 2 MiB
            # DEVICE_LOCAL alloc (eager ALLOC_PRIV)
            mems += [0x6000_0000_8001, 0x6000_0000_8002]
            seg_a1 += [
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=12 << 20,
                                     memoryTypeIndex=1, pNext=[]),
                    pMemory=mems[-2])),
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=2 << 20,
                                     memoryTypeIndex=0, pNext=[]),
                    pMemory=mems[-1])),
            ]
        if variant in ('evict', 'evict_full'):
            # §12.3 3d-d: B — a second lazy memory behind an extra
            # buffer.  Bound after A it lands DEVBACKED one extent
            # below A's top-of-window placement; its MAP_BLOB claims
            # A's base and evicts the squatter (or fails OOM when
            # evict_full filled the window below A).
            bufs.append(0x5000_0000_1000 + n_bind * 0x1000_0001)
            mems.append(0x6000_0000_1000 + n_bind * 0x1000_0001)
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=4096,
                                   usage=0x3, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=bufs[n_bind])),
                ('vkGetBufferMemoryRequirements', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    pMemoryRequirements=st('VkMemoryRequirements'))),
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=4096,
                                     memoryTypeIndex=1, pNext=[]),
                    pMemory=mems[n_bind])),
                ('vkBindBufferMemory', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    memory=mems[n_bind], memoryOffset=0)),
            ]
        if variant == 'rb_mapafter':
            # §12.3 3d-d: F — a FillBuffer target, also backed at bind
            # so the GPU write lands on a DEVBACKED extent the kernel
            # only learns at map time
            bufs.append(0x5000_0000_1000 + n_bind * 0x1000_0001)
            mems.append(0x6000_0000_1000 + n_bind * 0x1000_0001)
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=256,
                                   usage=0x2, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=bufs[n_bind])),
                ('vkGetBufferMemoryRequirements', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    pMemoryRequirements=st('VkMemoryRequirements'))),
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=256,
                                     memoryTypeIndex=1, pNext=[]),
                    pMemory=mems[n_bind])),
                ('vkBindBufferMemory', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    memory=mems[n_bind], memoryOffset=0)),
            ]
        if variant == 'donecol':
            # §7b/5a-ii: dst for the collision CopyBuffer — a
            # transfer-only buffer nothing reads back; its xf_done is
            # the second outst_q-tracked completion the TB collides
            # with the held EXECUTE_COMMANDS done
            bufs.append(0x5000_0000_1000 + n_bind * 0x1000_0001)
            mems.append(0x6000_0000_1000 + n_bind * 0x1000_0001)
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=128,
                                   usage=0x2, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=bufs[n_bind])),
                ('vkGetBufferMemoryRequirements', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    pMemoryRequirements=st('VkMemoryRequirements'))),
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=128,
                                     memoryTypeIndex=0, pNext=[]),
                    pMemory=mems[n_bind])),
                ('vkBindBufferMemory', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    memory=mems[n_bind], memoryOffset=0)),
            ]
        if variant in ('dispind', 'exec2nd'):
            # G3b-iii F8: dispind — DispatchIndirect operand buffer,
            # {0,0,0} (no-op arm) then {gx,gy,gz} staged by
            # UpdateBuffer at record time; exec2nd — the private
            # readback dst for the post-ExecuteCommands CopyBuffer
            bufs.append(0x5000_0000_1000 + n_bind * 0x1000_0001)
            mems.append(0x6000_0000_1000 + n_bind * 0x1000_0001)
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=64,
                                   usage=0x102, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=bufs[n_bind])),
                ('vkGetBufferMemoryRequirements', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    pMemoryRequirements=st('VkMemoryRequirements'))),
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=64,
                                     memoryTypeIndex=0, pNext=[]),
                    pMemory=mems[n_bind])),
                ('vkBindBufferMemory', dict(
                    device=V['dev'], buffer=bufs[n_bind],
                    memory=mems[n_bind], memoryOffset=0)),
            ]
        if variant == 'events':
            # G3b-iii F8: two events — E1 is set+waited inside the
            # buffer; E2 stays RESET at submit so the second
            # CmdWaitEvents stalls until the host vkSetEvent in
            # seg_b releases it
            ev_h = [V['fen'] + 0x2000_0001,
                    V['fen'] + 0x2000_0002]
            seg_a1 += [
                ('vkCreateEvent', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkEventCreateInfo', flags=0),
                    pEvent=ev_h[i])) for i in range(2)]
        if variant == 'recmany':
            # G3b-iii: record_many shape — four events cycle through
            # the 5 000 recorded Set/Reset pairs
            rm_ev = [V['fen'] + 0x2100_0000 + i for i in range(4)]
            seg_a1 += [
                ('vkCreateEvent', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkEventCreateInfo', flags=0),
                    pEvent=rm_ev[i])) for i in range(4)]
        if variant in ('xfer_copy', 'xfer_big', 'xfer_copy2',
                       'xfer_copymix'):
            # §12.3 C/5a: staging src buffer, fill target, readback —
            # pure transfer operands (not descriptor-bound).  xfer_big
            # (T4) adds two 1 MiB + 1 buffers: the CTS
            # memory.binding.*.buffer_1048577 whole-buffer copy shape
            xsz = [(0x3, 128), (0x2, 128), (0x2, 128)]
            if variant == 'xfer_big':
                xsz += [(0x3, BIG_XFER_SZ), (0x3, BIG_XFER_SZ)]
            for j, (usg, sz) in enumerate(xsz):
                bufs.append(0x5000_0000_1000 + (n_bind + j) *
                            0x1000_0001)
                mems.append(0x6000_0000_1000 + (n_bind + j) *
                            0x1000_0001)
                seg_a1 += [
                    ('vkCreateBuffer', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkBufferCreateInfo', size=sz,
                                       usage=usg, sharingMode=0,
                                       queueFamilyIndexCount=0,
                                       pQueueFamilyIndices=[]),
                        pBuffer=bufs[n_bind + j])),
                    ('vkGetBufferMemoryRequirements', dict(
                        device=V['dev'], buffer=bufs[n_bind + j],
                        pMemoryRequirements=st(
                            'VkMemoryRequirements'))),
                    ('vkAllocateMemory', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=sz,
                                         memoryTypeIndex=0, pNext=[]),
                        pMemory=mems[n_bind + j])),
                    ('vkBindBufferMemory', dict(
                        device=V['dev'], buffer=bufs[n_bind + j],
                        memory=mems[n_bind + j], memoryOffset=0)),
                ]
        for i, b in enumerate(vec['binds']):
            if 'img' not in b:
                continue
            # §12.3 C/5b: upload staging + readback buffers — pure
            # transfer operands (not descriptor-bound)
            for tag in ('st', 'rb'):
                j = len(bufs)
                bufs.append(0x5000_0000_1000 + j * 0x1000_0001)
                mems.append(0x6000_0000_1000 + j * 0x1000_0001)
                (stage_i if tag == 'st' else rb_i)[i] = j
                seg_a1 += [
                    ('vkCreateBuffer', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkBufferCreateInfo',
                                       size=img_foot(b),
                                       usage=0x1 if tag == 'st'
                                       else 0x2,
                                       sharingMode=0,
                                       queueFamilyIndexCount=0,
                                       pQueueFamilyIndices=[]),
                        pBuffer=bufs[j])),
                    ('vkGetBufferMemoryRequirements', dict(
                        device=V['dev'], buffer=bufs[j],
                        pMemoryRequirements=st(
                            'VkMemoryRequirements'))),
                    ('vkAllocateMemory', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=img_foot(b),
                                         memoryTypeIndex=0, pNext=[]),
                        pMemory=mems[j])),
                    ('vkBindBufferMemory', dict(
                        device=V['dev'], buffer=bufs[j],
                        memory=mems[j], memoryOffset=0)),
                ]
        if clr_b is not None:
            # §12.3 C/5b-r2: the CLEAR image (TRANSFER_SRC|DST usage
            # only — honest usage bits) + transfer-only staging and
            # readback buffers
            seg_a1 += [
                ('vkCreateImage', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkImageCreateInfo',
                        flags=0, imageType=1, format=clr['vkfmt'],
                        extent=st('VkExtent3D', width=clr['w'],
                                  height=clr['h'], depth=1),
                        mipLevels=clr['mips'],
                        arrayLayers=clr['layers'],
                        samples=1, tiling=0, usage=0x3,
                        sharingMode=0, queueFamilyIndexCount=0,
                        pQueueFamilyIndices=[], initialLayout=0),
                    pImage=cl_img)),
                ('vkGetImageMemoryRequirements', dict(
                    device=V['dev'], image=cl_img,
                    pMemoryRequirements=st(
                        'VkMemoryRequirements'))),
                ('vkAllocateMemory', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=img_foot(clr_b),
                                     memoryTypeIndex=0, pNext=[]),
                    pMemory=cl_imem)),
                ('vkBindImageMemory', dict(
                    device=V['dev'], image=cl_img, memory=cl_imem,
                    memoryOffset=0)),
            ]
            for bf, bmem, usg in ((cl_sbuf, cl_smem, 0x1),
                                  (cl_rbuf, cl_rmem, 0x2)):
                seg_a1 += [
                    ('vkCreateBuffer', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkBufferCreateInfo',
                                       size=img_foot(clr_b),
                                       usage=usg, sharingMode=0,
                                       queueFamilyIndexCount=0,
                                       pQueueFamilyIndices=[]),
                        pBuffer=bf)),
                    ('vkGetBufferMemoryRequirements', dict(
                        device=V['dev'], buffer=bf,
                        pMemoryRequirements=st(
                            'VkMemoryRequirements'))),
                    ('vkAllocateMemory', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=img_foot(clr_b),
                                         memoryTypeIndex=0, pNext=[]),
                        pMemory=bmem)),
                    ('vkBindBufferMemory', dict(
                        device=V['dev'], buffer=bf, memory=bmem,
                        memoryOffset=0)),
                ]

        if i2i:
            # §12.3 C/5a-r2: two transfer-only RGBA8_UNORM 16x16 images
            # (TRANSFER_SRC|DST usage) — cl_img is the copy source A,
            # cl_img2 the destination B — each with its own upload
            # staging buffer; cl_rbuf takes B's packed readback
            for imh, mmh in ((cl_img, cl_imem), (cl_img2, cl_imem2)):
                seg_a1 += [
                    ('vkCreateImage', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkImageCreateInfo',
                            flags=0, imageType=1, format=37,
                            extent=st('VkExtent3D', width=16,
                                      height=16, depth=1),
                            mipLevels=1, arrayLayers=1, samples=1,
                            tiling=0, usage=0x3, sharingMode=0,
                            queueFamilyIndexCount=0,
                            pQueueFamilyIndices=[], initialLayout=0),
                        pImage=imh)),
                    ('vkGetImageMemoryRequirements', dict(
                        device=V['dev'], image=imh,
                        pMemoryRequirements=st(
                            'VkMemoryRequirements'))),
                    ('vkAllocateMemory', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=img_foot(i2i_a),
                                         memoryTypeIndex=0, pNext=[]),
                        pMemory=mmh)),
                    ('vkBindImageMemory', dict(
                        device=V['dev'], image=imh, memory=mmh,
                        memoryOffset=0)),
                ]
            for bf, bmem, usg in ((cl_sbuf, cl_smem, 0x1),
                                  (cl_sbuf2, cl_smem2, 0x1),
                                  (cl_rbuf, cl_rmem, 0x2)):
                seg_a1 += [
                    ('vkCreateBuffer', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkBufferCreateInfo',
                                       size=img_foot(i2i_a),
                                       usage=usg, sharingMode=0,
                                       queueFamilyIndexCount=0,
                                       pQueueFamilyIndices=[]),
                        pBuffer=bf)),
                    ('vkGetBufferMemoryRequirements', dict(
                        device=V['dev'], buffer=bf,
                        pMemoryRequirements=st(
                            'VkMemoryRequirements'))),
                    ('vkAllocateMemory', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=img_foot(i2i_a),
                                         memoryTypeIndex=0, pNext=[]),
                        pMemory=bmem)),
                    ('vkBindBufferMemory', dict(
                        device=V['dev'], buffer=bf, memory=bmem,
                        memoryOffset=0)),
                ]

        # §12.3 F5: descriptor sets are aperture-resident — per-set
        # layout objects whose rows group vector binds sharing a
        # (set,binding) (count = largest element index + 1); dynamic
        # kinds come from the vector's aux.dyn flag.
        setnos = []
        for b in vec['binds']:
            if b['set'] not in setnos:
                setnos.append(b['set'])
        nsets = len(setnos)
        dsls = [V['dsl'] + k for k in range(nsets)]
        dsets = [V['ds'] + k for k in range(nsets)]
        srows = {s: [] for s in setnos}
        for i, b in enumerate(vec['binds']):
            kind = (1 if (variant == 'baddesc' and i == 0)
                    else b.get('kind', 0) if 'img' in b
                    else ((b.get('kind', 0) if b.get('kind', 0) in (8, 9)
                           else 9) if b.get('dyn') else 7))
            for rw in srows[b['set']]:
                if rw['binding'] == b['binding']:
                    rw['count'] = max(rw['count'], b['idx'] + 1)
                    break
            else:
                srows[b['set']].append(
                    dict(binding=b['binding'], kind=kind,
                         count=b['idx'] + 1))
        copy_sampler = None
        if variant == 'immutable_copy':
            original = next(a for cmd, a in seg_a1 if cmd == 'vkCreateSampler')
            args = dict(original)
            info = dict(original['pCreateInfo'])
            info['addressModeU'] = (info['addressModeU'] + 1) % 3
            copy_sampler = original['pSampler'] + 0x77
            args.update(pCreateInfo=info, pSampler=copy_sampler)
            seg_a1.append(('vkCreateSampler', args))
        if variant == 'immutable':
            # An unused standalone sampler array needs no descriptor writes.
            srows[setnos[0]].append(dict(binding=65535, kind=0, count=2))

        def immutable_samplers(setno, row):
            if variant not in ('immutable', 'immutable_copy') or row['kind'] not in (0, 1):
                return []
            elements = {b['idx']: smps[i] for i, b in enumerate(vec['binds'])
                        if b['set'] == setno and b['binding'] == row['binding']
                        and i in smps}
            if not elements:
                elements = {0: next(iter(smps.values()))}
            return [elements.get(i, next(iter(elements.values())))
                    for i in range(row['count'])]

        # G3b-ii modres: 12 identical-content modules (> 8 residency
        # slots) — distinct handles, so the ShaderCore cache must
        # evict/refill across the dispatch sweep
        nmods = 12 if variant == 'modres' else 1
        # modres needs 12+12 live ids: V[k] walks
        # 0x4000_0000_1000 + i*0x1000_0001, so sm+m / pipe+m would land
        # on the dsl/pl/pipe/dp/ds/cp/cb/fen ids — give the sweeps
        # their own bases in the 0x7xxx window (distinct wire ids are
        # all the hash ALLOC needs)
        sm_h = ([0x7000_0000_2000 + m * 0x1000_0001
                 for m in range(nmods)] if variant == 'modres'
                else [V['sm']])
        pipe_h = ([0x7100_0000_2000 + m * 0x1000_0001
                   for m in range(nmods)] if variant == 'modres'
                  else [V['pipe']])
        for m in range(nmods):
            seg_a1.append(('vkCreateShaderModule', dict(
                device=V['dev'],
                pCreateInfo=st('VkShaderModuleCreateInfo',
                               codeSize=len(vec['spv']) * 4,
                               pCode=vec['spv']),
                pShaderModule=sm_h[m])))
        for k, s in enumerate(setnos):
            seg_a1.append(('vkCreateDescriptorSetLayout', dict(
                device=V['dev'],
                pCreateInfo=st(
                    'VkDescriptorSetLayoutCreateInfo',
                    bindingCount=len(srows[s]),
                    pBindings=[st(
                        'VkDescriptorSetLayoutBinding',
                        binding=r['binding'],
                        descriptorCount=r['count'],
                        descriptorType=r['kind'],
                        stageFlags=0x20, pImmutableSamplers=immutable_samplers(s, r))
                        for r in srows[s]]),
                pSetLayout=dsls[k])))
        copy_layouts = [layout + 16 for layout in dsls]
        if variant == 'immutable_copy':
            originals = [a for cmd, a in seg_a1 if cmd == 'vkCreateDescriptorSetLayout']
            for k, original in enumerate(originals):
                args = dict(original)
                info = dict(original['pCreateInfo'])
                info['pBindings'] = [dict(b, pImmutableSamplers=[]) for b in info['pBindings']]
                args.update(pCreateInfo=info, pSetLayout=copy_layouts[k])
                seg_a1.append(('vkCreateDescriptorSetLayout', args))
        if variant == 'emptylayout':
            seg_a1.append(('vkCreateDescriptorSetLayout', dict(
                device=V['dev'],
                pCreateInfo=st('VkDescriptorSetLayoutCreateInfo',
                               bindingCount=0, pBindings=[]),
                pSetLayout=V['dsl'] + 32)))
        rows2 = None
        if variant in ('layoutmix', 'dslcompat'):
            # §12.3 F5-d: compatibility is by CONTENT — both variants
            # mint a second layout object and allocate set 0 from it
            # while the pipeline layout declares dsls[0].  dslcompat's
            # rows may be permuted -> the canonical hash matches ->
            # dispatch must run. layoutmix changes a descriptor count
            # (permuting pBindings is not an incompatibility).
            rows2 = [dict(r) for r in srows[setnos[0]]]
            if variant == 'layoutmix':
                rows2[0]['count'] += 1
            elif len(rows2) > 1:
                rows2 = [rows2[-1]] + rows2[:-1]
            seg_a1.append(('vkCreateDescriptorSetLayout', dict(
                device=V['dev'],
                pCreateInfo=st(
                    'VkDescriptorSetLayoutCreateInfo',
                    bindingCount=len(rows2),
                    pBindings=[st(
                        'VkDescriptorSetLayoutBinding',
                        binding=r['binding'],
                        descriptorCount=r['count'],
                        descriptorType=r['kind'],
                        stageFlags=0x20, pImmutableSamplers=[])
                        for r in rows2]),
                pSetLayout=V['dsl'] + 4)))
        seg_a1 += [
            ('vkCreatePipelineLayout', dict(
                device=V['dev'],
                pCreateInfo=st(
                    'VkPipelineLayoutCreateInfo',
                    setLayoutCount=nsets, pSetLayouts=dsls,
                    pushConstantRangeCount=1 if vec['push'] else 0,
                    pPushConstantRanges=[st(
                        'VkPushConstantRange', stageFlags=0x20,
                        offset=0, size=len(vec['push']) * 4)]
                    if vec['push'] else []),
                pPipelineLayout=V['pl'])),
        ]
        for pi in range(nmods):
            seg_a1.append(('vkCreateComputePipelines', dict(
                device=V['dev'], pipelineCache=0, createInfoCount=1,
                pCreateInfos=[st(
                    'VkComputePipelineCreateInfo',
                    stage=st('VkPipelineShaderStageCreateInfo',
                             stage=0x20,
                             module=sm_h[pi],
                             pName='main',
                             pSpecializationInfo=(
                                 # an 8-byte constant: the device has
                                 # no 64-bit spec constants ->
                                 # VK_ERROR_FEATURE_NOT_PRESENT (an
                                 # empty spec info is legal and would
                                 # create the pipeline)
                                 st('VkSpecializationInfo',
                                    mapEntryCount=1, pMapEntries=[
                                        st('VkSpecializationMapEntry',
                                           constantID=0, offset=0,
                                           size=8)],
                                    dataSize=8, pData=bytes(8))
                                 if variant == 'spec' else
                                 # specok: a live 4-byte override — the
                                 # spec-of-record exercises the
                                 # StPipeSp* ObjPay spec-block create
                                 # path and pipe_spec provenance
                                 st('VkSpecializationInfo',
                                    mapEntryCount=1, pMapEntries=[
                                        st('VkSpecializationMapEntry',
                                           constantID=0, offset=0,
                                           size=4)],
                                    dataSize=4,
                                    pData=(41).to_bytes(4, 'little'))
                                 if variant == 'specok' else None)),
                    layout=V['pl'], basePipelineHandle=0,
                    basePipelineIndex=0)],
                pPipelines=[pipe_h[pi]])))
        if variant == 'modres':
            # Vulkan permits destroying a module once its pipelines
            # exist: RETIRE_LAZY tombstones the id now and keeps a
            # zombie (pinned by pipe[MODRES_Z]) whose extent still
            # backs FILLs — the dispatch sweep below must execute it
            seg_a1.append(('vkDestroyShaderModule', dict(
                device=V['dev'],
                shaderModule=sm_h[5])))
        if variant == 'modgone':
            seg_a1.append(('vkDestroyShaderModule', dict(
                device=V['dev'], shaderModule=V['sm'])))
        note("B' segment A1: device, %d buffers+mems, module, layouts, "
             'pipeline' % n_bind)
        run_batches(compile_cmds(seg_a1))

        pipe_ok = (not vec['commit_fault']) and variant != 'spec'
        if not pipe_ok:
            # pipeline failed -> teardown the A1 objects only
            seg_t = [
                ('vkDestroyPipelineLayout', dict(
                    device=V['dev'], pipelineLayout=V['pl'])),
                ('vkDestroyDescriptorSetLayout', dict(
                    device=V['dev'], descriptorSetLayout=V['dsl'])),
                ('vkDestroyShaderModule', dict(
                    device=V['dev'], shaderModule=V['sm'])),
            ]
            for i, b in enumerate(vec['binds']):
                if 'img' in b:
                    if i in smps:
                        seg_t.append(('vkDestroySampler', dict(
                            device=V['dev'], sampler=smps[i])))
                    seg_t += [('vkDestroyImageView', dict(
                        device=V['dev'], imageView=views[i])),
                              ('vkDestroyImage', dict(
                                  device=V['dev'], image=imgs[i])),
                              ('vkFreeMemory', dict(
                                  device=V['dev'], memory=mems[i]))]
                else:
                    seg_t += [('vkDestroyBuffer', dict(
                        device=V['dev'], buffer=bufs[i])),
                              ('vkFreeMemory', dict(
                                  device=V['dev'], memory=mems[i]))]
            for i in stage_i:
                seg_t += [('vkDestroyBuffer', dict(
                    device=V['dev'], buffer=bufs[stage_i[i]])),
                          ('vkDestroyBuffer', dict(
                              device=V['dev'], buffer=bufs[rb_i[i]])),
                          ('vkFreeMemory', dict(
                              device=V['dev'], memory=mems[stage_i[i]])),
                          ('vkFreeMemory', dict(
                              device=V['dev'], memory=mems[rb_i[i]]))]
            seg_t += [('vkDestroyDevice', dict(device=V['dev'])),
                      ('vkDestroyInstance', dict(instance=V['inst']))]
            run_batches(compile_cmds(seg_t))
        else:
            # blob+map per memory (control queue), then guest writes
            # the initial buffer contents at the mapped offset
            blob_base = []
            for i, b in enumerate(vec['binds']):
                if variant == 'unbacked' and i == 0:
                    # no blob -> no MAP_BLOB -> mems[0] keeps its
                    # UNBACKED sentinel (§12.3 C)
                    blob_base.append(None)
                    continue
                if i in defer_s:
                    # §12.3 3d-d: the blob exists but the kernel's
                    # MAP_BLOB lands at the variant's own point — the
                    # memory rides its bind-time DEVBACKED extent
                    sz = img_foot(b) if 'img' in b else b['size']
                    base_b = create_blob_mem(RES_BLOB0 + i, sz,
                                             mems[i])
                    assert base_b is not None, 'memory blob refused'
                    blob_base.append(None)
                    continue
                sz = img_foot(b) if 'img' in b else b['size']
                base_b = create_blob_mem(RES_BLOB0 + i, sz, mems[i])
                assert base_b is not None, 'memory blob refused'
                # guest-visible base = the kernel's map offset (the
                # create-time private base is released at MAP_BLOB)
                base_b = map_blob(RES_BLOB0 + i)
                blob_base.append(base_b)
                if 'img' not in b:
                    apw(base_b, vec['inits'][i])
            # §12.3 C/5b: blob+map the image staging + readback
            # buffers; the upload staging receives the device-layout
            # init bytes — the image itself is only ever written by
            # vkCmdCopyBufferToImage
            stage_base, rb_base = {}, {}
            for i in stage_i:
                for j in (stage_i[i], rb_i[i]):
                    base_b = create_blob_mem(
                        RES_BLOB0 + j, img_foot(vec['binds'][i]),
                        mems[j])
                    assert base_b is not None, 'img blob refused'
                    base_b = map_blob(RES_BLOB0 + j)
                    blob_base.append(base_b)
                    if j == stage_i[i]:
                        stage_base[i] = base_b
                        apw(base_b, vec['inits'][i])
                    else:
                        rb_base[i] = base_b
            clr_img_base = clr_st_base = clr_rb_base = None
            if clr_b is not None:
                # §12.3 C/5b-r2: blob+map the CLEAR image memory and
                # both transfer buffers; the upload staging receives
                # the device-layout init bytes — the image itself is
                # only ever written by the cbuf's records
                for mid in (cl_imem, cl_smem, cl_rmem):
                    rid = RES_BLOB0 + len(blob_base)
                    base_b = create_blob_mem(rid, img_foot(clr_b),
                                             mid)
                    assert base_b is not None, 'clear blob refused'
                    blob_base.append(map_blob(rid))
                clr_img_base, clr_st_base, clr_rb_base = \
                    blob_base[-3:]
                apw(clr_st_base, clr_init)
            i2i_img_base = i2i_img2_base = i2i_st_base = \
                i2i_st2_base = i2i_rb_base = None
            if i2i:
                # blob+map both i2i images and the three transfer
                # buffers; each upload staging receives its pattern's
                # device-layout bytes — the images are only ever
                # written by the cbuf's records
                for mid in (cl_imem, cl_smem, cl_imem2, cl_smem2,
                            cl_rmem):
                    rid = RES_BLOB0 + len(blob_base)
                    base_b = create_blob_mem(rid, img_foot(i2i_a),
                                             mid)
                    assert base_b is not None, 'i2i blob refused'
                    blob_base.append(map_blob(rid))
                (i2i_img_base, i2i_st_base, i2i_img2_base,
                 i2i_st2_base, i2i_rb_base) = blob_base[-5:]
                apw(i2i_st_base, i2i_init)
                apw(i2i_st2_base, i2i_initB)
            if variant == 'memsplit':
                # the lazy type-1 memory takes backing only here, via
                # MAP_BLOB -> ALLOC_AT in the guest window
                base_ms = create_blob_mem(RES_BLOB0 + 8, 12 << 20,
                                          mems[-2])
                assert base_ms is not None, 'memsplit blob refused'
                base_ms = map_blob(RES_BLOB0 + 8)
                apw(base_ms, [0x5EA1_0000, 0x5EA1_0001])
                W(TP_CHECK, CK_APR, 2, base_ms)
                rec(EK_APRCHK, base_ms, 0x5EA1_0000, 0x5EA1_0000, 0)
                rec(EK_APRCHK, base_ms + 4, 0x5EA1_0001,
                    0x5EA1_0001, 0)
                # the 2 MiB type-0 alloc goes through the same
                # private-eager -> guest-window relocation
                base_dl = create_blob_mem(RES_BLOB0 + 9, 2 << 20,
                                          mems[-1])
                assert base_dl is not None, 'memsplit blob refused'
                base_dl = map_blob(RES_BLOB0 + 9)
                apw(base_dl, [0x0B10_0000])
                W(TP_CHECK, CK_APR, 1, base_dl)
                rec(EK_APRCHK, base_dl, 0x0B10_0000, 0x0B10_0000, 0)
            if variant == 'donecol':
                # backing blob for the collision-copy scratch buffer,
                # same shape as the other transfer-only operands
                base_b = create_blob_mem(RES_BLOB0 + n_bind, 128,
                                         mems[n_bind])
                assert base_b is not None, 'donecol blob refused'
                blob_base.append(map_blob(RES_BLOB0 + n_bind))
            if variant in ('dispind', 'exec2nd'):
                # G3b-iii F8: backing blob for the extra buffer —
                # dispind pre-stages the two operands at bytes 0/16
                # ({0,0,0} no-op arm, then {gx,gy,gz}); exec2nd's is
                # the private copy dst
                base_b = create_blob_mem(RES_BLOB0 + n_bind, 64,
                                         mems[n_bind])
                assert base_b is not None, 'dispind blob refused'
                blob_base.append(map_blob(RES_BLOB0 + n_bind))
                if variant == 'dispind':
                    apw(blob_base[n_bind],
                        [0, 0, 0, 0, vec['gx'], vec['gy'],
                         vec['gz'], 0])
            if variant in ('xfer_copy', 'xfer_big', 'xfer_copy2',
                           'xfer_copymix'):
                # memory-backed blobs for the transfer-only buffers;
                # the guest stages the copy source contents
                for j in range(5 if variant == 'xfer_big' else 3):
                    base_b = create_blob_mem(RES_BLOB0 + n_bind + j,
                                             BIG_XFER_SZ if j >= 3 else 128,
                                             mems[n_bind + j])
                    assert base_b is not None, 'xfer blob refused'
                    base_b = map_blob(RES_BLOB0 + n_bind + j)
                    blob_base.append(base_b)
                apw(blob_base[n_bind], XFER_STAGE_W)
                if variant == 'xfer_big':
                    # T4: distinctive tail of the 1 MiB + 1 source: the 8
                    # words ending at byte 0x100000, plus the final odd
                    # byte (0x100000) in the low lane of the next word
                    apw(blob_base[n_bind + 3] + BIG_XFER_SZ - 33,
                        BIG_TAIL_W)
                    apw(blob_base[n_bind + 3] + BIG_XFER_SZ - 1, [0xEE])
            if variant == 'badmem':
                create_blob_mem(199, 4096, 0xDEADBEEF)

            # ---- segment A part 2: descriptors + cmdbuf + fence ------ #
            # pool capacity = every row element of every set; the
            # poolfull variant sizes maxSets one short and asks for
            # nsets+1 sets so the last AllocateDescriptorSets element
            # answers VK_ERROR_OUT_OF_POOL_MEMORY.
            psizes = []
            psums = {}
            for s in setnos:
                for rw in (rows2 if variant == 'layoutmix'
                           and s == setnos[0] else srows[s]):
                    psums[rw['kind']] = psums.get(rw['kind'], 0) + \
                        rw['count']
            # dcopy: one staging set per real set (same layout) receives
            # the writes; pDescriptorCopies then moves every element
            # into the real sets — the pool holds both
            is_dcopy = variant in ('dcopy', 'immutable_copy')
            for k in sorted(psums):
                psizes.append(st('VkDescriptorPoolSize', type=k,
                                 descriptorCount=psums[k] *
                                 (2 if is_dcopy else 1)))
            extra = 1 if variant == 'poolfull' else 0
            stg_sets = [V['ds'] + 8 + k for k in range(nsets)] \
                if is_dcopy else []
            alloc_lays = [(V['dsl'] + 4
                           if variant in ('layoutmix', 'dslcompat')
                           and k == 0 else dsls[k])
                          for k in range(nsets)] + \
                         [dsls[0]] * extra + \
                         ((copy_layouts if variant == 'immutable_copy' else dsls[:nsets])
                          if is_dcopy else [])
            alloc_sets = dsets + [V['ds'] + 7] * extra + stg_sets
            if variant == 'emptylayout':
                # Allocate empty first, then fill an exact-sized pool. Stale
                # sizing state would consume the real set's record backing.
                alloc_lays.insert(0, V['dsl'] + 32)
                alloc_sets.insert(0, V['ds'] + 32)
            # update writes: one VkWriteDescriptorSet per bind element —
            # or, in multiwr, the Mesa shape: one write per (set,binding)
            # whose descriptorCount spans the array, exercising the
            # multi-element record-write loop
            if variant == 'multiwr':
                _grp = {}
                for _i, _b in enumerate(vec['binds']):
                    _grp.setdefault((_b['set'], _b['binding']),
                                    []).append((_i, _b))
                upd_w = []
                for (_gs, _gb), _mem in _grp.items():
                    _mem.sort(key=lambda t: t[1]['idx'])
                    upd_w.append(st(
                        'VkWriteDescriptorSet',
                        dstSet=dsets[setnos.index(_gs)],
                        dstBinding=_gb,
                        dstArrayElement=_mem[0][1]['idx'],
                        descriptorCount=len(_mem),
                        descriptorType=(
                            _mem[0][1].get('kind', 0)
                            if 'img' in _mem[0][1]
                            else ((_mem[0][1].get('kind', 0)
                                   if _mem[0][1].get('kind', 0) in (8, 9)
                                   else 9) if _mem[0][1].get('dyn') else 7)),
                        pImageInfo=[st(
                            'VkDescriptorImageInfo',
                            sampler=smps.get(_i, 0),
                            imageView=views.get(_i, 0),
                            imageLayout=0)
                            for _i, _b in _mem if 'img' in _b],
                        pTexelBufferView=[],
                        pBufferInfo=[st(
                            'VkDescriptorBufferInfo', buffer=bufs[_i],
                            offset=0, range=_b['size'])
                            for _i, _b in _mem if 'img' not in _b]))
            else:
                upd_w = [st(
                    'VkWriteDescriptorSet',
                    dstSet=dsets[setnos.index(b['set'])],
                    dstBinding=b['binding'],
                    dstArrayElement=b['idx'],
                    descriptorCount=1,
                    # baddesc: the layout declares binding 0 as a
                    # combined image sampler but the write posts a
                    # buffer descriptor — the type mismatch poisons
                    # the set (§12.1 F5) -> DEVICE_LOST at dispatch
                    descriptorType=(b.get('kind', 0) if 'img' in b
                                    else ((b.get('kind', 0)
                                           if b.get('kind', 0) in (8, 9)
                                           else 9) if b.get('dyn') else 7))
                    if not (variant == 'kindmix'
                            and i == first_img_i and 'img' in b)
                    # kindmix: the write posts a different image kind
                    # than the DSL row (SAMPLED vs STORAGE) -> the
                    # update-time type check poisons the set
                    else (3 if b.get('kind', 0) != 3 else 2),
                    # §12.3 C/5b: image binds post
                    # VkDescriptorImageInfo {sampler, view, layout}
                    pImageInfo=[st('VkDescriptorImageInfo',
                                   sampler=0 if variant == 'immutable'
                                   else copy_sampler if variant == 'immutable_copy'
                                   else smps.get(i, 0),
                                   imageView=views.get(i, 0),
                                   imageLayout=0)]
                                if 'img' in b else [],
                    pTexelBufferView=[],
                    # descoob/updoob: a descriptor view whose
                    # offset+range runs past the buffer — the F5
                    # update-time bounds check fails the element and
                    # stores an elok=0 record (DI-L2): accesses
                    # robust-fault, the dispatch completes
                    pBufferInfo=[st(
                        'VkDescriptorBufferInfo', buffer=bufs[i],
                        offset=(64 if variant == 'descoob'
                                and i == 1 else 0),
                        range=(512 if variant == 'descoob'
                               and i == 1 else
                               b['size'] * 2 if variant == 'updoob'
                               and i == 0 else b['size']))]
                        if 'img' not in b else [])
                    for i, b in enumerate(vec['binds'])]
            if variant == 'immutable':
                # A standalone immutable sampler needs no descriptor write.
                upd_w = [w for w in upd_w if w['descriptorType'] != 0]
            upd_c = []
            if is_dcopy:
                # write into the staging twin, then copy element-wise
                # (src and dst array elements = the bind's idx, so array
                # binds exercise non-zero element offsets)
                for w, b in zip(upd_w, vec['binds']):
                    k = setnos.index(b['set'])
                    w['dstSet'] = stg_sets[k]
                    upd_c.append(st('VkCopyDescriptorSet',
                                    srcSet=stg_sets[k],
                                    srcBinding=b['binding'],
                                    srcArrayElement=b['idx'],
                                    dstSet=dsets[k],
                                    dstBinding=b['binding'],
                                    dstArrayElement=b['idx'],
                                    descriptorCount=1))
            seg_a2 = [
                ('vkCreateDescriptorPool', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkDescriptorPoolCreateInfo',
                                   maxSets=nsets * (2 if is_dcopy else 1) +
                                       (1 if variant == 'emptylayout' else 0),
                                   poolSizeCount=len(psizes),
                                   pPoolSizes=psizes),
                    pDescriptorPool=V['dp'])),
                ('vkAllocateDescriptorSets', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkDescriptorSetAllocateInfo',
                                     descriptorPool=V['dp'],
                                     descriptorSetCount=nsets + extra +
                                         (1 if variant == 'emptylayout' else 0),
                                     pSetLayouts=alloc_lays),
                    pDescriptorSets=alloc_sets)),
                ('vkUpdateDescriptorSets', dict(
                    device=V['dev'], descriptorWriteCount=len(upd_w),
                    pDescriptorWrites=upd_w,
                    descriptorCopyCount=len(upd_c),
                    pDescriptorCopies=upd_c)),
                ('vkCreateCommandPool', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkCommandPoolCreateInfo',
                                   queueFamilyIndex=0),
                    pCommandPool=V['cp'])),
                ('vkAllocateCommandBuffers', dict(
                    device=V['dev'],
                    pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                     commandPool=V['cp'], level=0,
                                     commandBufferCount=1),
                    pCommandBuffers=[V['cb']])),
                ('vkBeginCommandBuffer', dict(
                    commandBuffer=V['cb'],
                    pBeginInfo=st('VkCommandBufferBeginInfo', flags=0,
                                  pInheritanceInfo=None))),
            ]
            if variant != 'nopipe':
                seg_a2.append(('vkCmdBindPipeline', dict(
                    commandBuffer=V['cb'], pipelineBindPoint=1,
                    pipeline=V['pipe'])))
            seg_a2.append(('vkCmdBindDescriptorSets', dict(
                commandBuffer=V['cb'], pipelineBindPoint=1,
                layout=V['pl'], firstSet=0,
                descriptorSetCount=nsets,
                pDescriptorSets=dsets,
                dynamicOffsetCount=len(vec['dyn_off']),
                pDynamicOffsets=[d['off']
                                 for d in vec['dyn_off']])))
            if variant == 'donecol':
                # §7b/5a-ii: directed done-queue collision.  Buffer
                # order is dispatch FIRST, then EXECUTE_COMMANDS
                # (generic work whose completion the TB sink holds)
                # then CopyBuffer — the colliding pair must be the
                # last two completions of the submission, because
                # every merged work_done_i pulse also decrements
                # outst_q: a merge that still has a later sh_done to
                # repay the deficit drains anyway.  With the exec and
                # copy completions coinciding last, a merged pulse
                # strands outst_q at 1 — StFinalDrain never exits and
                # the fence never signals; the queue serializes both.
                # cb2 is a real secondary buffer so the record's
                # operand handle resolves; the copy dst is the
                # variant's private scratch buffer.
                cb2 = V['fen'] + 0x1000_0001
                seg_a2 += [
                    ('vkAllocateCommandBuffers', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                         commandPool=V['cp'], level=1,
                                         commandBufferCount=1),
                        pCommandBuffers=[cb2])),
                    ('vkCmdDispatch', dict(
                        commandBuffer=V['cb'], groupCountX=vec['gx'],
                        groupCountY=vec['gy'],
                        groupCountZ=vec['gz'])),
                    ('vkCmdExecuteCommands', dict(
                        commandBuffer=V['cb'], commandBufferCount=1,
                        pCommandBuffers=[cb2])),
                    ('vkCmdCopyBuffer', dict(
                        commandBuffer=V['cb'],
                        srcBuffer=bufs[0], dstBuffer=bufs[n_bind],
                        regionCount=1,
                        pRegions=[st('VkBufferCopy', srcOffset=0,
                                     dstOffset=0, size=32)])),
                ]
            if variant == 'deadpool':
                # §12.3 F5: the bound sets' pool dies before the
                # submit — dispatch assembly's pool READSLOT fails
                # -> DEVICE_LOST
                seg_a2.append(('vkDestroyDescriptorPool', dict(
                    device=V['dev'], descriptorPool=V['dp'])))
            if vec['push']:
                seg_a2.append(('vkCmdPushConstants', dict(
                    commandBuffer=V['cb'], layout=V['pl'],
                    stageFlags=0x20, offset=0,
                    size=len(vec['push']) * 4,
                    pValues=b''.join(struct.pack('<I', w)
                                     for w in vec['push']))))
            for i, b in enumerate(vec['binds']):
                if 'img' not in b:
                    continue
                # §12.3 C/5b: upload the device-layout init bytes
                # through vkCmdCopyBufferToImage (one region per
                # (mip,layer), rowLength = pitch/bpp)
                regs = img_regions(b, pack=0)
                if variant == 'xfer_img_oob' and i == first_img_i:
                    # extent past the mip bounds -> the engine refuses
                    # before any write -> DEVICE_LOST.  (r0 names the
                    # ring-0 record above — do not shadow it)
                    reg0 = dict(regs[0])
                    reg0['ext'] = (reg0['ext'][0] + 1, reg0['ext'][1],
                                   reg0['ext'][2])
                    regs[0] = reg0
                if variant == 'blit_scaled' and i == first_img_i:
                    # T1 negative: a 2x scaled blit — the xfer runs only
                    # unscaled blits and refuses this one before any
                    # write -> DEVICE_LOST
                    bl = dict(aspectMask=1, mipLevel=0, baseArrayLayer=0,
                              layerCount=1)
                    seg_a2.append(('vkCmdBlitImage', dict(
                        commandBuffer=V['cb'], srcImage=imgs[i],
                        srcImageLayout=6, dstImage=imgs[i],
                        dstImageLayout=7, regionCount=1,
                        pRegions=[st('VkImageBlit',
                            srcSubresource=st('VkImageSubresourceLayers',
                                              **bl),
                            srcOffsets=[st('VkOffset3D', x=0, y=0, z=0),
                                        st('VkOffset3D', x=1, y=1, z=1)],
                            dstSubresource=st('VkImageSubresourceLayers',
                                              **bl),
                            dstOffsets=[st('VkOffset3D', x=0, y=0, z=0),
                                        st('VkOffset3D', x=2, y=2, z=1)])],
                        filter=0)))
                seg_a2.append(('vkCmdCopyBufferToImage', dict(
                    commandBuffer=V['cb'],
                    srcBuffer=bufs[stage_i[i]], dstImage=imgs[i],
                    dstImageLayout=5, regionCount=len(regs),
                    pRegions=[st('VkBufferImageCopy',
                                 bufferOffset=r['bufferOffset'],
                                 bufferRowLength=r['bufferRowLength'],
                                 bufferImageHeight=r['bufferImageHeight'],
                                 imageSubresource=st(
                                     'VkImageSubresourceLayers',
                                     aspectMask=r['sub'][0],
                                     mipLevel=r['sub'][1],
                                     baseArrayLayer=r['sub'][2],
                                     layerCount=r['sub'][3]),
                                 imageOffset=st('VkOffset3D', x=0,
                                                y=0, z=0),
                                 imageExtent=st('VkExtent3D',
                                                width=r['ext'][0],
                                                height=r['ext'][1],
                                                depth=r['ext'][2]))
                              for r in regs])))
            if variant == 'blit_id' and first_img_i is not None:
                # T1 positive: an unscaled 1x1 self-blit after the upload
                # runs as I2I and rewrites the texel with itself — the
                # dispatch output equals texfetch_1, and the record must
                # complete (no DEVICE_LOST)
                bl = dict(aspectMask=1, mipLevel=0, baseArrayLayer=0,
                          layerCount=1)
                seg_a2.append(('vkCmdBlitImage', dict(
                    commandBuffer=V['cb'], srcImage=imgs[first_img_i],
                    srcImageLayout=6, dstImage=imgs[first_img_i],
                    dstImageLayout=7, regionCount=1,
                    pRegions=[st('VkImageBlit',
                        srcSubresource=st('VkImageSubresourceLayers', **bl),
                        srcOffsets=[st('VkOffset3D', x=0, y=0, z=0),
                                    st('VkOffset3D', x=1, y=1, z=1)],
                        dstSubresource=st('VkImageSubresourceLayers', **bl),
                        dstOffsets=[st('VkOffset3D', x=0, y=0, z=0),
                                    st('VkOffset3D', x=1, y=1, z=1)])],
                    filter=0)))
            if clr_b is not None:
                # §12.3 C/5b-r2: B2I upload (one region per mip,layer,
                # pitch rows) -> CLEAR the variant's subresource
                # ranges -> packed I2B readback.  clear_oob's ranges
                # fail validation -> the record writes nothing and the
                # submission dies.
                regs = img_regions(clr_b, pack=0)
                seg_a2.append(x2('vkCmdCopyBufferToImage', dict(
                    commandBuffer=V['cb'],
                    srcBuffer=cl_sbuf, dstImage=cl_img,
                    dstImageLayout=5, regionCount=len(regs),
                    pRegions=[st('VkBufferImageCopy',
                                 bufferOffset=r['bufferOffset'],
                                 bufferRowLength=r['bufferRowLength'],
                                 bufferImageHeight=r['bufferImageHeight'],
                                 imageSubresource=st(
                                     'VkImageSubresourceLayers',
                                     aspectMask=r['sub'][0],
                                     mipLevel=r['sub'][1],
                                     baseArrayLayer=r['sub'][2],
                                     layerCount=r['sub'][3]),
                                 imageOffset=st('VkOffset3D', x=0,
                                                y=0, z=0),
                                 imageExtent=st('VkExtent3D',
                                                width=r['ext'][0],
                                                height=r['ext'][1],
                                                depth=r['ext'][2]))
                              for r in regs])))
                if 'dw' in clr:
                    # §12.3 depth clear: pDepthStencil carries
                    # {depth fp32 bits, stencil}; ranges are DEPTH
                    # aspect, 5 words each, no colour words
                    seg_a2.append(('vkCmdClearDepthStencilImage', dict(
                        commandBuffer=V['cb'], image=cl_img,
                        imageLayout=5,
                        pDepthStencil=st('VkClearDepthStencilValue',
                                         depth=clr['dw'],
                                         stencil=clr['st']),
                        rangeCount=len(clr['ranges']),
                        pRanges=[st('VkImageSubresourceRange',
                                    aspectMask=asp, baseMipLevel=bm,
                                    levelCount=lc, baseArrayLayer=bl,
                                    layerCount=nl)
                                 for asp, bm, lc, bl, nl in
                                 clr['ranges']])))
                else:
                    seg_a2.append(('vkCmdClearColorImage', dict(
                        commandBuffer=V['cb'], image=cl_img,
                        imageLayout=5,
                        pColor=st('VkClearColorValue',
                                  uint32=list(clr['cw'])),
                        rangeCount=len(clr['ranges']),
                        pRanges=[st('VkImageSubresourceRange',
                                    aspectMask=asp, baseMipLevel=bm,
                                    levelCount=lc, baseArrayLayer=bl,
                                    layerCount=nl)
                                 for asp, bm, lc, bl, nl in
                                 clr['ranges']])))
                regs = img_regions(clr_b, pack=1)
                seg_a2.append(x2('vkCmdCopyImageToBuffer', dict(
                    commandBuffer=V['cb'],
                    srcImage=cl_img, srcImageLayout=5,
                    dstBuffer=cl_rbuf, regionCount=len(regs),
                    pRegions=[st('VkBufferImageCopy',
                                 bufferOffset=r['bufferOffset'],
                                 bufferRowLength=r['bufferRowLength'],
                                 bufferImageHeight=r['bufferImageHeight'],
                                 imageSubresource=st(
                                     'VkImageSubresourceLayers',
                                     aspectMask=r['sub'][0],
                                     mipLevel=r['sub'][1],
                                     baseArrayLayer=r['sub'][2],
                                     layerCount=r['sub'][3]),
                                 imageOffset=st('VkOffset3D', x=0,
                                                y=0, z=0),
                                 imageExtent=st('VkExtent3D',
                                                width=r['ext'][0],
                                                height=r['ext'][1],
                                                depth=r['ext'][2]))
                              for r in regs])))
            if i2i:
                # §12.3 C/5a-r2: base B2I uploads of pattern A -> image
                # A and pattern B -> image B, then the A->B operation
                # (CopyImage 2-region / BlitImage 1-region, base or
                # promoted *2), then a base packed I2B readback of B.
                # src layout 6, dst layout 7 (transitions are no-ops).
                sub = dict(aspectMask=1, mipLevel=0, baseArrayLayer=0,
                           layerCount=1)
                for sbf, dimg, dlay in ((cl_sbuf, cl_img, 6),
                                        (cl_sbuf2, cl_img2, 7)):
                    regs = img_regions(i2i_a, pack=0)
                    seg_a2.append(('vkCmdCopyBufferToImage', dict(
                        commandBuffer=V['cb'], srcBuffer=sbf,
                        dstImage=dimg, dstImageLayout=dlay,
                        regionCount=len(regs),
                        pRegions=[st('VkBufferImageCopy',
                                     bufferOffset=r['bufferOffset'],
                                     bufferRowLength=r['bufferRowLength'],
                                     bufferImageHeight=
                                     r['bufferImageHeight'],
                                     imageSubresource=st(
                                         'VkImageSubresourceLayers',
                                         aspectMask=r['sub'][0],
                                         mipLevel=r['sub'][1],
                                         baseArrayLayer=r['sub'][2],
                                         layerCount=r['sub'][3]),
                                     imageOffset=st('VkOffset3D', x=0,
                                                    y=0, z=0),
                                     imageExtent=st('VkExtent3D',
                                                    width=r['ext'][0],
                                                    height=r['ext'][1],
                                                    depth=r['ext'][2]))
                                  for r in regs])))
                if variant in ('i2i_copy', 'i2i_copy2'):
                    # two regions: src(2,1) 5x3 -> dst(7,9) and
                    # src(0,8) 4x4 -> dst(0,0)
                    seg_a2.append(x2('vkCmdCopyImage', dict(
                        commandBuffer=V['cb'], srcImage=cl_img,
                        srcImageLayout=6, dstImage=cl_img2,
                        dstImageLayout=7, regionCount=2,
                        pRegions=[
                            st('VkImageCopy',
                               srcSubresource=st(
                                   'VkImageSubresourceLayers', **sub),
                               srcOffset=st('VkOffset3D', x=2, y=1,
                                            z=0),
                               dstSubresource=st(
                                   'VkImageSubresourceLayers', **sub),
                               dstOffset=st('VkOffset3D', x=7, y=9,
                                            z=0),
                               extent=st('VkExtent3D', width=5,
                                         height=3, depth=1)),
                            st('VkImageCopy',
                               srcSubresource=st(
                                   'VkImageSubresourceLayers', **sub),
                               srcOffset=st('VkOffset3D', x=0, y=8,
                                            z=0),
                               dstSubresource=st(
                                   'VkImageSubresourceLayers', **sub),
                               dstOffset=st('VkOffset3D', x=0, y=0,
                                            z=0),
                               extent=st('VkExtent3D', width=4,
                                         height=4, depth=1))])))
                else:
                    # blit: one unscaled unflipped region — src rect
                    # (2,1)-(7,4) -> dst rect (7,9)-(12,12), filter 0
                    seg_a2.append(x2('vkCmdBlitImage', dict(
                        commandBuffer=V['cb'], srcImage=cl_img,
                        srcImageLayout=6, dstImage=cl_img2,
                        dstImageLayout=7, regionCount=1,
                        pRegions=[st('VkImageBlit',
                            srcSubresource=st(
                                'VkImageSubresourceLayers', **sub),
                            srcOffsets=[st('VkOffset3D', x=2, y=1, z=0),
                                        st('VkOffset3D', x=7, y=4,
                                           z=1)],
                            dstSubresource=st(
                                'VkImageSubresourceLayers', **sub),
                            dstOffsets=[st('VkOffset3D', x=7, y=9, z=0),
                                        st('VkOffset3D', x=12, y=12,
                                           z=1)])],
                        filter=0)))
                regs = img_regions(i2i_b, pack=1)
                seg_a2.append(('vkCmdCopyImageToBuffer', dict(
                    commandBuffer=V['cb'], srcImage=cl_img2,
                    srcImageLayout=7, dstBuffer=cl_rbuf,
                    regionCount=len(regs),
                    pRegions=[st('VkBufferImageCopy',
                                 bufferOffset=r['bufferOffset'],
                                 bufferRowLength=r['bufferRowLength'],
                                 bufferImageHeight=r['bufferImageHeight'],
                                 imageSubresource=st(
                                     'VkImageSubresourceLayers',
                                     aspectMask=r['sub'][0],
                                     mipLevel=r['sub'][1],
                                     baseArrayLayer=r['sub'][2],
                                     layerCount=r['sub'][3]),
                                 imageOffset=st('VkOffset3D', x=0,
                                                y=0, z=0),
                                 imageExtent=st('VkExtent3D',
                                                width=r['ext'][0],
                                                height=r['ext'][1],
                                                depth=r['ext'][2]))
                              for r in regs])))
            if imgs:
                # §12.3 5b: image layout transitions are no-ops on the
                # single device layout but must be accepted
                seg_a2.append(('vkCmdPipelineBarrier', dict(
                    commandBuffer=V['cb'],
                    srcStageMask=0x2, dstStageMask=0x8,
                    dependencyFlags=0,
                    memoryBarrierCount=0, pMemoryBarriers=[],
                    bufferMemoryBarrierCount=0,
                    pBufferMemoryBarriers=[],
                    imageMemoryBarrierCount=len(imgs),
                    pImageMemoryBarriers=[st(
                        'VkImageMemoryBarrier',
                        srcAccessMask=0x80, dstAccessMask=0x100,
                        oldLayout=0, newLayout=5,
                        srcQueueFamilyIndex=0xFFFFFFFF,
                        dstQueueFamilyIndex=0xFFFFFFFF,
                        image=imgs[i],
                        subresourceRange=st(
                            'VkImageSubresourceRange', aspectMask=1,
                            baseMipLevel=0,
                            levelCount=vec['binds'][i]['img']['mips'],
                            baseArrayLayer=0,
                            layerCount=vec['binds'][i]['img']
                                        ['layers']))
                        for i in imgs])))
            # §12.3 C/5a: xfer records before the dispatch — the copy
            # feeds the shader's input buffer (barrier orders it), the
            # update patches it; the negatives append a refusing copy
            # after the dispatch instead
            if variant == 'xfer_big':
                # T4: ONE region copying the whole 1 MiB + 1 buffer
                seg_a2.append(('vkCmdCopyBuffer', dict(
                    commandBuffer=V['cb'],
                    srcBuffer=bufs[n_bind + 3], dstBuffer=bufs[n_bind + 4],
                    regionCount=1,
                    pRegions=[st('VkBufferCopy', srcOffset=0, dstOffset=0,
                                 size=BIG_XFER_SZ)])))
            if variant in ('xfer_copy', 'xfer_big', 'xfer_copy2',
                           'xfer_copymix'):
                seg_a2.append(x2('vkCmdCopyBuffer', dict(
                    commandBuffer=V['cb'],
                    srcBuffer=bufs[n_bind], dstBuffer=bufs[0],
                    regionCount=2,
                    pRegions=[
                        st('VkBufferCopy', srcOffset=4, dstOffset=12,
                           size=32),
                        st('VkBufferCopy', srcOffset=68, dstOffset=76,
                           size=16)]),
                    yes=variant in ('xfer_copy2', 'xfer_copymix')))
                seg_a2.append(('vkCmdPipelineBarrier', dict(
                    commandBuffer=V['cb'],
                    srcStageMask=0x2000, dstStageMask=0x8,
                    dependencyFlags=0,
                    memoryBarrierCount=0, pMemoryBarriers=[],
                    bufferMemoryBarrierCount=0, pBufferMemoryBarriers=[],
                    imageMemoryBarrierCount=0, pImageMemoryBarriers=[])))
            elif variant == 'xfer_update':
                seg_a2.append(('vkCmdUpdateBuffer', dict(
                    commandBuffer=V['cb'], dstBuffer=bufs[0],
                    dstOffset=16, dataSize=64,
                    pData=b''.join(struct.pack(
                        '<I', (0xC0FF_0000 + i) & 0xFFFFFFFF)
                        for i in range(16)))))
            if variant == 'rb_mapafter':
                # §12.3 3d-d: the fill writes F's DEVBACKED extent —
                # the GPU write -> fence -> map readback arm
                seg_a2.append(('vkCmdFillBuffer', dict(
                    commandBuffer=V['cb'], dstBuffer=bufs[n_bind],
                    dstOffset=0, size=0xFFFFFFFFFFFFFFFF,
                    data=RB_FILL_W)))
            if variant == 'worksink':
                # WORK-class record no engine owns: it issues on the
                # cmdexec generic work port and a WorkSink=0 backend
                # answers it UNSUPPORTED one cycle later.  (This arm used
                # vkCmdDispatchIndirect until G3b-iii routed it to the
                # shader engine.)  vkCmdBlitImage LOOKUPs its images at
                # record time, so the arm needs an image session.
                assert first_img_i >= 0, 'worksink needs an image bind'
                ws_im = imgs[first_img_i]
                ws_lay = dict(aspectMask=1, mipLevel=0, baseArrayLayer=0,
                              layerCount=1)
                # (vkCmdBlitImage filled this role until T1 routed blit to
                # the xfer engine; vkCmdResolveImage is still unrouted)
                seg_a2.append(('vkCmdResolveImage', dict(
                    commandBuffer=V['cb'], srcImage=ws_im,
                    srcImageLayout=6, dstImage=ws_im, dstImageLayout=7,
                    regionCount=1, pRegions=[st('VkImageResolve',
                        srcSubresource=st('VkImageSubresourceLayers',
                                          **ws_lay),
                        srcOffset=st('VkOffset3D', x=0, y=0, z=0),
                        dstSubresource=st('VkImageSubresourceLayers',
                                          **ws_lay),
                        dstOffset=st('VkOffset3D', x=0, y=0, z=0),
                        extent=st('VkExtent3D', width=1, height=1,
                                  depth=1))])))
            elif variant == 'modres':
                # G3b-ii: dispatch all 12 pipelines in order, twice —
                # pass 1 fills the 8 residency slots then evicts for
                # 9..12; pass 2 re-FILLs the evicted handles.  pipe[5]
                # rides a zombie module.  Outputs are identical, so
                # the readback gate below is unchanged.
                for _p2 in range(2):
                    for m2 in range(nmods):
                        seg_a2.append(('vkCmdBindPipeline', dict(
                            commandBuffer=V['cb'], pipelineBindPoint=1,
                            pipeline=pipe_h[m2])))
                        seg_a2.append(('vkCmdDispatch', dict(
                            commandBuffer=V['cb'], groupCountX=vec['gx'],
                            groupCountY=vec['gy'],
                            groupCountZ=vec['gz'])))
            elif variant == 'zerodisp':
                # C1 (cts empty_workgroup_*): a zero-dimension
                # dispatch must be a no-op that cannot disturb the
                # real dispatch that follows it in the same buffer
                seg_a2.append(('vkCmdDispatch', dict(
                    commandBuffer=V['cb'], groupCountX=0,
                    groupCountY=2, groupCountZ=3)))
                seg_a2.append(('vkCmdDispatch', dict(
                    commandBuffer=V['cb'], groupCountX=vec['gx'],
                    groupCountY=vec['gy'], groupCountZ=vec['gz'])))
            elif variant == 'dispind':
                # G3b-iii F8: DispatchIndirect — operand {0,0,0}
                # (no-op arm) then {gx,gy,gz}, both staged in the
                # blob-backed operand buffer at bytes 0/16
                seg_a2 += [
                    ('vkCmdDispatchIndirect', dict(
                        commandBuffer=V['cb'], buffer=bufs[n_bind],
                        offset=0)),
                    ('vkCmdDispatchIndirect', dict(
                        commandBuffer=V['cb'], buffer=bufs[n_bind],
                        offset=16)),
                ]
            elif variant == 'dispbase':
                # G3b-iii F8: DispatchBase — the base group offsets
                # WorkgroupId/GlobalInvocationId; the dispbase shvec's
                # oracle image carries the same base (vec['wb']) so the
                # readback expectation shifts identically
                gbx, gby, gbz = vec['wb']
                seg_a2.append(('vkCmdDispatchBase', dict(
                    commandBuffer=V['cb'],
                    baseGroupX=gbx, baseGroupY=gby, baseGroupZ=gbz,
                    groupCountX=vec['gx'], groupCountY=vec['gy'],
                    groupCountZ=vec['gz'])))
            elif variant == 'exec2nd':
                # G3b-iii F8: two real secondaries (one EMPTY — zero
                # records exercises the one-deep stack's immediate
                # pop), then a record AFTER ExecuteCommands proves
                # primary execution continues at its own cursor; the
                # copy lands the dispatch outputs in rb for the
                # readback gate
                cb2 = V['fen'] + 0x1000_0001
                cb3 = V['fen'] + 0x1000_0002
                seg_a2 += [
                    ('vkAllocateCommandBuffers', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                         commandPool=V['cp'], level=1,
                                         commandBufferCount=2),
                        pCommandBuffers=[cb2, cb3])),
                    ('vkBeginCommandBuffer', dict(
                        commandBuffer=cb2,
                        pBeginInfo=st('VkCommandBufferBeginInfo',
                                      flags=0,
                                      pInheritanceInfo=st(
                                          'VkCommandBufferInheritanceInfo',
                                          renderPass=0, subpass=0,
                                          framebuffer=0,
                                          occlusionQueryEnable=0,
                                          queryFlags=0,
                                          pipelineStatistics=0)))),
                    ('vkCmdDispatch', dict(
                        commandBuffer=cb2, groupCountX=vec['gx'],
                        groupCountY=vec['gy'],
                        groupCountZ=vec['gz'])),
                    ('vkEndCommandBuffer', dict(commandBuffer=cb2)),
                    ('vkBeginCommandBuffer', dict(
                        commandBuffer=cb3,
                        pBeginInfo=st('VkCommandBufferBeginInfo',
                                      flags=0,
                                      pInheritanceInfo=st(
                                          'VkCommandBufferInheritanceInfo',
                                          renderPass=0, subpass=0,
                                          framebuffer=0,
                                          occlusionQueryEnable=0,
                                          queryFlags=0,
                                          pipelineStatistics=0)))),
                    ('vkEndCommandBuffer', dict(commandBuffer=cb3)),
                    ('vkCmdExecuteCommands', dict(
                        commandBuffer=V['cb'], commandBufferCount=2,
                        pCommandBuffers=[cb2, cb3])),
                    # shader-write -> transfer-read ordering: the
                    # copy's aperture reads must not race the
                    # secondary's still-in-flight dispatch
                    ('vkCmdPipelineBarrier', dict(
                        commandBuffer=V['cb'],
                        srcStageMask=0x2000, dstStageMask=0x8,
                        dependencyFlags=0,
                        memoryBarrierCount=0, pMemoryBarriers=[],
                        bufferMemoryBarrierCount=0,
                        pBufferMemoryBarriers=[],
                        imageMemoryBarrierCount=0,
                        pImageMemoryBarriers=[])),
                    ('vkCmdCopyBuffer', dict(
                        commandBuffer=V['cb'],
                        srcBuffer=bufs[0], dstBuffer=bufs[n_bind],
                        regionCount=1,
                        pRegions=[st('VkBufferCopy', srcOffset=0,
                                     dstOffset=0, size=32)])),
                ]
            elif variant == 'events':
                # G3b-iii F8: CmdSetEvent->CmdWaitEvents in one buffer
                # (passes at the barrier drain), then a second
                # WaitEvents on the still-RESET E2 as the LAST record —
                # the submission stalls on the poll until the host
                # vkSetEvent in seg_b releases it
                seg_a2 += [
                    ('vkCmdDispatch', dict(
                        commandBuffer=V['cb'], groupCountX=vec['gx'],
                        groupCountY=vec['gy'],
                        groupCountZ=vec['gz'])),
                    ('vkCmdSetEvent', dict(
                        commandBuffer=V['cb'], event=ev_h[0],
                        stageMask=0x800)),
                    ('vkCmdWaitEvents', dict(
                        commandBuffer=V['cb'], eventCount=1,
                        pEvents=[ev_h[0]],
                        srcStageMask=0x2000, dstStageMask=0x8,
                        memoryBarrierCount=0, pMemoryBarriers=[],
                        bufferMemoryBarrierCount=0,
                        pBufferMemoryBarriers=[],
                        imageMemoryBarrierCount=0,
                        pImageMemoryBarriers=[])),
                    ('vkCmdWaitEvents', dict(
                        commandBuffer=V['cb'], eventCount=1,
                        pEvents=[ev_h[1]],
                        srcStageMask=0x2000, dstStageMask=0x8,
                        memoryBarrierCount=0, pMemoryBarriers=[],
                        bufferMemoryBarrierCount=0,
                        pBufferMemoryBarriers=[],
                        imageMemoryBarrierCount=0,
                        pImageMemoryBarriers=[])),
                ]
            elif variant == 'recmany':
                # G3b-iii: record_many shape — 5 000
                # CmdSetEvent/CmdResetEvent pairs grow ~160 record
                # chunks so the sequential cursor + prefetch hop a
                # chunk boundary ~160 times in one submission; every
                # pair ends RESET so a post-fence vkGetEventStatus
                # answering RESET proves the tail record executed.
                # The closing dispatch keeps the readback gate
                for i in range(5000):
                    seg_a2.append(('vkCmdSetEvent', dict(
                        commandBuffer=V['cb'], event=rm_ev[i & 3],
                        stageMask=0x800)))
                    seg_a2.append(('vkCmdResetEvent', dict(
                        commandBuffer=V['cb'], event=rm_ev[i & 3],
                        stageMask=0x800)))
                seg_a2.append(('vkCmdDispatch', dict(
                    commandBuffer=V['cb'], groupCountX=vec['gx'],
                    groupCountY=vec['gy'], groupCountZ=vec['gz'])))
            elif variant != 'donecol':
                # donecol emits its dispatch ahead of the collision
                # pair above instead
                seg_a2.append(('vkCmdDispatch', dict(
                    commandBuffer=V['cb'], groupCountX=vec['gx'],
                    groupCountY=vec['gy'], groupCountZ=vec['gz'])))
            for i, b in enumerate(vec['binds']):
                if 'img' not in b:
                    continue
                # §12.3 C/5b: post-dispatch readback — packed rows
                regs = img_regions(b, pack=1)
                seg_a2.append(('vkCmdCopyImageToBuffer', dict(
                    commandBuffer=V['cb'],
                    srcImage=imgs[i], srcImageLayout=5,
                    dstBuffer=bufs[rb_i[i]], regionCount=len(regs),
                    pRegions=[st('VkBufferImageCopy',
                                 bufferOffset=r['bufferOffset'],
                                 bufferRowLength=r['bufferRowLength'],
                                 bufferImageHeight=r['bufferImageHeight'],
                                 imageSubresource=st(
                                     'VkImageSubresourceLayers',
                                     aspectMask=r['sub'][0],
                                     mipLevel=r['sub'][1],
                                     baseArrayLayer=r['sub'][2],
                                     layerCount=r['sub'][3]),
                                 imageOffset=st('VkOffset3D', x=0,
                                                y=0, z=0),
                                 imageExtent=st('VkExtent3D',
                                                width=r['ext'][0],
                                                height=r['ext'][1],
                                                depth=r['ext'][2]))
                              for r in regs])))
            if variant in ('xfer_copy', 'xfer_big', 'xfer_copy2',
                           'xfer_copymix'):
                # post-dispatch: fill a third buffer to its end, then
                # copy the shader's output into the readback buffer
                seg_a2.append(('vkCmdFillBuffer', dict(
                    commandBuffer=V['cb'], dstBuffer=bufs[n_bind + 1],
                    dstOffset=0, size=0xFFFFFFFFFFFFFFFF,
                    data=XFER_FILL_W)))
                seg_a2.append(x2('vkCmdCopyBuffer', dict(
                    commandBuffer=V['cb'],
                    srcBuffer=bufs[1], dstBuffer=bufs[n_bind + 2],
                    regionCount=1,
                    pRegions=[st('VkBufferCopy', srcOffset=0,
                                 dstOffset=0, size=128)])))
            elif variant in ('xfer_oob', 'xfer_oob2'):
                # dst extent past the buffer end -> the engine refuses
                # before any write -> DEVICE_LOST
                seg_a2.append(x2('vkCmdCopyBuffer', dict(
                    commandBuffer=V['cb'],
                    srcBuffer=bufs[0], dstBuffer=bufs[1],
                    regionCount=1,
                    pRegions=[st('VkBufferCopy', srcOffset=0,
                                 dstOffset=96, size=64)])))
            elif variant == 'xfer_overlap':
                # same-buffer overlapping copy -> refused before any
                # beat -> DEVICE_LOST
                seg_a2.append(('vkCmdCopyBuffer', dict(
                    commandBuffer=V['cb'],
                    srcBuffer=bufs[0], dstBuffer=bufs[0],
                    regionCount=1,
                    pRegions=[st('VkBufferCopy', srcOffset=0,
                                 dstOffset=64, size=128)])))
            seg_a2 += [
                ('vkEndCommandBuffer', dict(commandBuffer=V['cb'])),
                ('vkCreateFence', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkFenceCreateInfo', flags=0),
                    pFence=V['fen'])),
            ]
            if variant == 'lostbuf':
                # buffer destroyed after UpdateDescriptorSets: the
                # submit-time LOOKUP in dispatch assembly must fail
                seg_a2.append(('vkDestroyBuffer', dict(
                    device=V['dev'], buffer=bufs[0])))
            note("B' segment A2: descriptors, cmdbuf, dispatch, fence")
            run_batches(compile_cmds(seg_a2))
            if variant in ('immutable', 'immutable_copy'):
                for k, setno in enumerate(setnos):
                    status, _, de = fm.resolve(dsets[k], KIND['VkDescriptorSet'])
                    assert status == 'OK'
                    dead, le = fm.dset_dead(de)
                    assert not dead
                    for row in fm.lay_rows(le):
                        if not row['immutable']:
                            continue
                        spec = next(r for r in srows[setno] if r['binding'] == row['binding'])
                        for element, sid in enumerate(immutable_samplers(setno, spec)):
                            bi = next(i for i, handle in smps.items() if handle == sid)
                            image = vec['binds'][bi]['img']
                            address = ((de['aux'] & 0x1FFFFFF) << 2) + \
                                32 * (row['off'] + element)
                            W(TP_CHECK, CK_APR, 2, address + 20)
                            for word in range(2):
                                expected = image['s%d' % word]
                                rec(EK_APRCHK, address + 20 + 4 * word,
                                    expected, expected, 0)
                            if row['type'] == 0:
                                W(TP_CHECK, CK_APR, 1, address + 8)
                                rec(EK_APRCHK, address + 8, 0x100, 0x100, 0)

            if variant in ('ubo_bindfirst', 'defer2'):
                # §12.3 3d-d: the record was minted while the memory
                # sat on its DEVBACKED extent — the kernel's MAP_BLOB
                # now relocates it to K and the guest posts the UBO
                # image at the mapped offset; the dispatch resolves
                # the new base through the record's {gen,slot} handle
                # (defer2: this is bind 0 — the input)
                blob_base[0] = map_blob(RES_BLOB0)
                apw(blob_base[0], vec['inits'][0])

            # ---- segment B: submit + wait ----------------------------- #
            seg_b = [
                ('vkQueueSubmit', dict(
                    queue=V['queue'], submitCount=1,
                    pSubmits=[st(
                        'VkSubmitInfo', waitSemaphoreCount=0,
                        pWaitSemaphores=[], pWaitDstStageMask=[],
                        commandBufferCount=1,
                        pCommandBuffers=[V['cb']],
                        signalSemaphoreCount=0,
                        pSignalSemaphores=[])],
                    fence=V['fen'])),
                ('vkDeviceWaitIdle', dict(device=V['dev'])),
                ('vkWaitForFences', dict(
                    device=V['dev'], fenceCount=1, pFences=[V['fen']],
                    waitAll=1, timeout=0xFFFFFFFFFFFFFFFF)),
                ('vkGetFenceStatus', dict(device=V['dev'],
                                          fence=V['fen'])),
            ]
            if variant == 'events':
                # G3b-iii F8: the host vkSetEvent lands while cmdexec
                # is still parked on the second CmdWaitEvents' poll —
                # vkDeviceWaitIdle/vkWaitForFences must not precede it
                # or the release can never be delivered
                seg_b.insert(1, ('vkSetEvent', dict(
                    device=V['dev'], event=ev_h[1])))
            if variant == 'reloc_hold':
                # §12.3 3d-d: MAP_BLOB races the in-flight submission —
                # vgctl holds new dequeues, drains the engines to
                # idle, relocates.  The submit inside seg_b then acts
                # as "the next submission sees the new base" arm.
                note("B' submit; MAP_BLOB lands while in flight")
                run_batches(compile_cmds(seg_b[:1]))
                blob_base[defer_i] = map_blob(RES_BLOB0 + defer_i)
            note("B' segment B: QueueSubmit + waits")
            run_batches(compile_cmds(seg_b))

            if variant == 'events':
                # G3b-iii F8: after the fence — both events SET(3);
                # vkResetEvent drops E1 to RESET(4)
                run_batches(compile_cmds([
                    ('vkGetEventStatus', dict(
                        device=V['dev'], event=ev_h[0])),
                    ('vkGetEventStatus', dict(
                        device=V['dev'], event=ev_h[1])),
                    ('vkResetEvent', dict(
                        device=V['dev'], event=ev_h[0])),
                    ('vkGetEventStatus', dict(
                        device=V['dev'], event=ev_h[0])),
                ]))
            if variant == 'recmany':
                # every event's last pair ended RESET(4)
                run_batches(compile_cmds([
                    ('vkGetEventStatus', dict(
                        device=V['dev'], event=rm_ev[i]))
                    for i in range(4)]))

            # ---- §12.3 3d-d post-submit relocation arms -------------- #
            if variant == 'rb_mapafter':
                # GPU writes (fill + dispatch) landed on the DEVBACKED
                # extents; the kernel's maps now relocate F and the
                # output buffer to their kernel offsets — the mover
                # carries the contents
                create_blob_mem(RES_F, 256, mems[n_bind])
                K = map_blob(RES_F)
                W(TP_CHECK, CK_APR, 64, K)
                for j in range(64):
                    rec(EK_APRCHK, K + 4 * j, RB_FILL_W,
                        RB_FILL_W, 0)
                blob_base[defer_i] = map_blob(RES_BLOB0 + defer_i)
            if variant == 'defer2':
                # §12.3 3d-d: the output's first map arrives after the
                # fence — its DEVBACKED extent (written by the
                # dispatch) relocates to the kernel offset with the
                # contents carried, like rb_mapafter's output
                blob_base[n_bind - 1] = \
                    map_blob(RES_BLOB0 + n_bind - 1)
            if variant in ('evict', 'evict_full'):
                # A sits DEVBACKED at B_A; B (bound after A) sits just
                # below at B_B.  B's MAP_BLOB claims A's base: the
                # squatter scan evicts A to an exclusion-aware
                # ALLOC_HI replacement — or, when evict_full filled
                # every page outside A's extent, the map answers
                # ERR_OUT_OF_MEMORY with nothing moved.
                _st, _s, ame = fm.resolve(mems[defer_i],
                                          KIND['VkDeviceMemory'])
                B_A = (ame['aux'] >> 32) & 0xFFFFFFFF
                _st, _s, bme = fm.resolve(mems[n_bind],
                                          KIND['VkDeviceMemory'])
                B_B = (bme['aux'] >> 32) & 0xFFFFFFFF
                if variant == 'evict_full':
                    # fill every free run of the guest window — the
                    # squatter's exclusion-aware ALLOC_HI then has
                    # nowhere to land (the extents outside A are all
                    # busy: rings/blobs/record store, B, and A itself)
                    i, nfill = 0, 0
                    while i < VGP_GUEST_PAGES:
                        if tm.ap_pages[i]:
                            i += 1
                            continue
                        j = i
                        while j < VGP_GUEST_PAGES and \
                                not tm.ap_pages[j]:
                            j += 1
                        create_blob(RES_FILL + nfill,
                                    (j - i) * VGP_PAGE)
                        map_blob(RES_FILL + nfill,
                                 offset=i * VGP_PAGE)
                        nfill += 1
                        i = j
                create_blob_mem(RES_EVICT, 4096, mems[n_bind])
                map_blob(RES_EVICT, offset=B_A,
                         expect_err=(VG_ERR_OOM
                                     if variant == 'evict_full'
                                     else None))
                if variant == 'evict_full':
                    # nothing moved — release the fills and carry on
                    for fi in range(nfill):
                        b = tm.blobs[RES_FILL + fi]
                        tm.ap_free(b['base_w'], b['size'])
                        submit(VG_RESOURCE_UNREF, [RES_FILL + fi, 0],
                               ctx=CTX_ID, exp_type=VG_RESP_NODATA)
                        tm.blobs.pop(RES_FILL + fi)
                # a dispatch on A after the eviction proves the record
                # resolves the moved extent through the handle; its
                # own map then relocates it to the kernel offset
                run_batches(compile_cmds([seg_b[0], seg_b[2]]))
                blob_base[defer_i] = map_blob(RES_BLOB0 + defer_i)
            if variant == 'stale_mem':
                # §12.3 3d-d: the input's memory dies and a fresh
                # alloc reuses its ObjTab slot — the record's
                # {gen,slot} is stale, the LSU resolves a null record,
                # loads read zeros, no DEVICE_LOST
                run_batches(compile_cmds([
                    ('vkFreeMemory', dict(device=V['dev'],
                                          memory=mems[0])),
                    ('vkAllocateMemory', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=4096,
                                         memoryTypeIndex=0,
                                         pNext=[]),
                        pMemory=0x6000_0000_8010)),
                    seg_b[0], seg_b[2]]))

            if variant == 'lostbuf':
                # §12.3 3d-c review: recycle the lost fence's executor
                # slot — a fresh vkCreateFence must see clean
                # signaled/lost state even though the slot's previous
                # occupant ended DEVICE_LOST (the bits live in cmdexec
                # keyed by slot, not by object).  Without the
                # create-time clear the status read reports LOST.
                seg_f = [
                    ('vkDestroyFence', dict(device=V['dev'],
                                            fence=V['fen'])),
                    ('vkCreateFence', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkFenceCreateInfo', flags=0),
                        pFence=V['fen'] + 1)),
                    ('vkGetFenceStatus', dict(device=V['dev'],
                                              fence=V['fen'] + 1)),
                ]
                note("B' fence-recycle: destroy+create+status")
                run_batches(compile_cmds(seg_f))

            # ---- §7a gates at the aperture ---------------------------- #
            lost = variant in ('lostbuf', 'baddesc', 'nopipe',
                               'bindoob', 'worksink',
                               'layoutmix', 'deadpool',
                               'xfer_oob', 'xfer_oob2', 'xfer_overlap',
                               'unbacked',
                               'kindmix',
                               'xfer_img_oob', 'unnorm', 'clear_oob',
                               'clear_ds_asp',
                               'bind_full', 'blit_scaled')
            # DI-L2: descoob/updoob/badfmt/viewoob are element-level
            # descriptor failures -> robust-zero completion, so they take
            # the readback path with recomputed robust-zero outputs.
            rz_outs = robust_zero_outs(vec, variant)
            eff_outs = rz_outs if rz_outs is not None else vec['outs']
            if not lost:
                # §12.3 F5: the descriptor record-store image — every
                # record word (zeroed or {base,size,kind,flags}) must
                # match what the front wrote through the ap port
                for dsi in dsets:
                    dst_, _dss, dse = fm.resolve(
                        dsi, KIND['VkDescriptorSet'])
                    if dst_ != 'OK':
                        continue
                    sbase = (dse['aux'] & 0x1FFFFFF) << 2
                    lsl = (dse['aux'] >> 32) & 0xFFFF
                    sbyt = fm.ent[lsl]['aux'] & 0xFFFF
                    W(TP_CHECK, CK_APR, sbyt // 4, sbase)
                    for j in range(sbyt // 4):
                        w = fm.apm.get((sbase >> 2) + j, 0)
                        rec(EK_APRCHK, sbase + 4 * j, w, w, 0)
                    note("B' gates: %d descriptor record words"
                         % (sbyt // 4))
                if variant in ('xfer_copy', 'xfer_update', 'xfer_big',
                               'xfer_copy2', 'xfer_copymix'):
                    # §12.3 C/5a: the copy/update ran before the
                    # dispatch (barrier ordering) — the shader's
                    # expected output is the spirv_model run on the
                    # *modified* input image
                    if variant in ('xfer_copy', 'xfer_big',
                                   'xfer_copy2', 'xfer_copymix'):
                        inb = splice_bytes(vec['inits'][0], 12,
                                           XFER_STAGE_W, 4, 32)
                        inb = splice_bytes(inb, 76,
                                           XFER_STAGE_W, 68, 16)
                    else:
                        inb = splice_bytes(vec['inits'][0], 16,
                                           XFER_UPD_W, 0, 64)
                    mw = [len(vec['spv']), len(vec['binds']),
                          len(vec['push']), vec['gx'], vec['gy'],
                          vec['gz'], 0, 0] + list(vec['spv'])
                    for i, b in enumerate(vec['binds']):
                        mw += [b['set'], b['binding'], b['size'],
                               blob_base[i],
                               (b['idx'] | (b.get('dyn', 0) << 8)
                                | ((b.get('kind', 0) or 7) << 16))]
                    mw += list(vec['push'])
                    mw += [len(vec['dyn_off'])]
                    for d in vec['dyn_off']:
                        mw += [d['set'], d['ord'], d['off']]
                    for i, b in enumerate(vec['binds']):
                        mw += inb if i == 0 else list(vec['inits'][i])
                    cm = spirv_model.Model(mw)
                    cm.run()
                    couts = cm.outputs()
                    ccls = cm.out_classes()
                    for o in vec['outs']:
                        k = o['bind_idx']
                        base_b = blob_base[k]
                        nw = o['size'] // 4
                        W(TP_CHECK, CK_APR, nw, base_b)
                        for j in range(nw):
                            rec(EK_APRCHK, base_b + 4 * j,
                                couts[k][j], couts[k][j],
                                1 if ccls[k][j] == 'f' else 0)
                    if variant in ('xfer_copy', 'xfer_big',
                                   'xfer_copy2', 'xfer_copymix'):
                        # proof the copy landed: the input buffer's
                        # aperture image itself
                        base_b = blob_base[0]
                        W(TP_CHECK, CK_APR, len(inb), base_b)
                        for j, w in enumerate(inb):
                            rec(EK_APRCHK, base_b + 4 * j, w, w, 0)
                        if variant == 'xfer_big':
                            # T4: the whole-buffer copy reached the tail
                            bb = blob_base[n_bind + 4] + BIG_XFER_SZ - 33
                            W(TP_CHECK, CK_APR, 9, bb)
                            for j, w in enumerate(BIG_TAIL_W + [0xEE]):
                                rec(EK_APRCHK, bb + 4 * j, w, w, 0)
                        # fill target: 128 B of the pattern word
                        base_b = blob_base[n_bind + 1]
                        W(TP_CHECK, CK_APR, 32, base_b)
                        for j in range(32):
                            rec(EK_APRCHK, base_b + 4 * j,
                                XFER_FILL_W, XFER_FILL_W, 0)
                        # readback buffer: byte copy of the output
                        base_b = blob_base[n_bind + 2]
                        exp_rb = (couts[1] if 1 in couts
                                  else list(vec['inits'][1]))
                        W(TP_CHECK, CK_APR, 32, base_b)
                        for j in range(32):
                            rec(EK_APRCHK, base_b + 4 * j,
                                exp_rb[j], exp_rb[j], 0)
                        note("B' gates: xfer_copy oracle+%d buf words"
                             % (len(inb) + 32 + 32))
                    else:
                        note("B' gates: xfer_update oracle words")
                else:
                    for o in eff_outs:
                        k = o['bind_idx']
                        im = vec['binds'][k].get('img')
                        if im is not None:
                            # §12.3 C/5b: the gate is the
                            # CopyImageToBuffer readback — packed rows
                            # lifted out of the device layout — plus
                            # the image aperture footprint itself
                            # (device layout, padding included)
                            pm = img_pack(o['model'], im)
                            po = img_pack(o['oracle'], im)
                            pc = img_pack(o['cls'], im)
                            base_b = rb_base[k]
                            W(TP_CHECK, CK_APR, len(pm), base_b)
                            for j in range(len(pm)):
                                rec(EK_APRCHK, base_b + 4 * j,
                                    pm[j], po[j], pc[j])
                            base_b = blob_base[k]
                            W(TP_CHECK, CK_APR, len(o['model']),
                              base_b)
                            for j in range(len(o['model'])):
                                rec(EK_APRCHK, base_b + 4 * j,
                                    o['model'][j], o['oracle'][j],
                                    o['cls'][j])
                            continue
                        base_b = blob_base[k]
                        nw = o['size'] // 4
                        # §12.3 3d-d stale_mem: the stale record
                        # resolves null — loads read zeros and the
                        # output is a zero image
                        om = ([0] * nw if variant == 'stale_mem'
                              else o['model'])
                        oo = ([0] * nw if variant == 'stale_mem'
                              else o['oracle'])
                        W(TP_CHECK, CK_APR, nw, base_b)
                        for j in range(nw):
                            rec(EK_APRCHK, base_b + 4 * j,
                                om[j], oo[j], o['cls'][j])
                    # §12.3 C/5b: in-only images also read back —
                    # checks the CopyBufferToImage upload verbatim
                    out_idx = set(o['bind_idx'] for o in eff_outs)
                    for i, b in enumerate(vec['binds']):
                        if 'img' not in b or i in out_idx:
                            continue
                        # in-only image: the footprint must equal the
                        # upload verbatim (B2I is same-address) and the
                        # packed readback must equal the packed init.
                        # badfmt's vkCreateImage is refused, so its
                        # image is dead: the B2I no-ops and both read
                        # back the zero image.
                        iw = (vec['inits'][i] if not (
                            variant == 'badfmt' and i == first_img_i)
                            else [0] * len(vec['inits'][i]))
                        base_b = blob_base[i]
                        W(TP_CHECK, CK_APR, len(iw), base_b)
                        for j in range(len(iw)):
                            rec(EK_APRCHK, base_b + 4 * j,
                                iw[j], iw[j], 0)
                        base_b = rb_base[i]
                        pm = img_pack(iw, b['img'])
                        W(TP_CHECK, CK_APR, len(pm), base_b)
                        for j in range(len(pm)):
                            rec(EK_APRCHK, base_b + 4 * j,
                                pm[j], pm[j], 0)
                    note("B' gates: %d output words checked"
                         % sum(o['size'] // 4 for o in eff_outs))
            else:
                note("B' gates: dispatch lost (%s), no readback"
                     % variant)

            if clr_b is not None:
                # §12.3 C/5b-r2: the CLEAR gates — the image aperture
                # footprint bit-exact (positive: model-cleared words;
                # clear_oob: the uploaded init verbatim, proving the
                # refused record wrote nothing), then the packed I2B
                # readback on positive arms.  The footprint's pitch
                # padding is never written by B2I — clr_dev masks the
                # staging pattern to the (layer,mip) row data.
                clr_dev = img_dev_foot(model, clr_init, clr_im)
                clr_refused = variant in ('clear_oob', 'clear_ds_asp')
                if clr_refused:
                    clr_exp = clr_dev
                elif 'dw' in clr:
                    clr_exp = img_dclear_words(model, clr_dev, clr_im,
                                               clr['dw'], clr['ranges'])
                else:
                    clr_exp = img_clear_words(model, clr_dev, clr_im,
                                              clr['cw'], clr['ranges'])
                W(TP_CHECK, CK_APR, len(clr_exp), clr_img_base)
                for j, w in enumerate(clr_exp):
                    rec(EK_APRCHK, clr_img_base + 4 * j, w, w, 0)
                if not clr_refused:
                    pm = img_pack(clr_exp, clr_im)
                    W(TP_CHECK, CK_APR, len(pm), clr_rb_base)
                    for j, w in enumerate(pm):
                        rec(EK_APRCHK, clr_rb_base + 4 * j, w, w, 0)
                note("B' gates: clear %s %d footprint words%s"
                     % (variant, len(clr_exp),
                        ' + packed readback'
                        if not clr_refused else ''))

            if i2i:
                # §12.3 C/5a-r2: the I2I gates — image A's footprint is
                # the uploaded pattern verbatim (the op only reads it);
                # image B's is pattern B with the destination rectangles
                # replaced by A's source texels (the guard elsewhere is
                # B's own inverse pattern); the packed I2B readback must
                # equal packed expected B.  Computed from the two
                # patterns via img_dev_foot/img_i2i_words, not the
                # model's transfer path.
                i2i_regs = ([(2, 1, 7, 9, 5, 3), (0, 8, 0, 0, 4, 4)]
                            if variant in ('i2i_copy', 'i2i_copy2')
                            else [(2, 1, 7, 9, 5, 3)])
                a_dev = img_dev_foot(model, i2i_init, i2i_im)
                b_dev = img_dev_foot(model, i2i_initB, i2i_im)
                b_exp = img_i2i_words(model, b_dev, a_dev, i2i_im,
                                      i2i_regs)
                W(TP_CHECK, CK_APR, len(a_dev), i2i_img_base)
                for j, w in enumerate(a_dev):
                    rec(EK_APRCHK, i2i_img_base + 4 * j, w, w, 0)
                W(TP_CHECK, CK_APR, len(b_exp), i2i_img2_base)
                for j, w in enumerate(b_exp):
                    rec(EK_APRCHK, i2i_img2_base + 4 * j, w, w, 0)
                pm = img_pack(b_exp, i2i_im)
                W(TP_CHECK, CK_APR, len(pm), i2i_rb_base)
                for j, w in enumerate(pm):
                    rec(EK_APRCHK, i2i_rb_base + 4 * j, w, w, 0)
                note("B' gates: i2i %s %d A words + %d B words + readback"
                     % (variant, len(a_dev), len(b_exp)))

            if variant == 'poolreset':
                # §12.3 D per-frame pool reset: alloc N sets, reset,
                # realloc the same ids (legal only once RETIRE_KIDS
                # has killed them), three cycles; the live count must
                # return to baseline each time.  Then destroy a pool
                # with live sets and prove the children died by
                # re-minting the same set ids under a fresh pool.
                note("B' poolreset: alloc/reset x3 + "
                     'destroy-with-live')
                psizes3 = [st('VkDescriptorPoolSize', type=k,
                              descriptorCount=psums[k] * 3)
                           for k in sorted(psums)]
                dsets2 = [V['ds'] + 8 + k for k in range(3)]
                run_batches(compile_cmds([(
                    'vkCreateDescriptorPool', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkDescriptorPoolCreateInfo',
                                       maxSets=3,
                                       poolSizeCount=len(psizes3),
                                       pPoolSizes=psizes3),
                        pDescriptorPool=V['dp'] + 1))]))
                live_base = fm.live_cnt
                for _cyc in range(3):
                    run_batches(compile_cmds([
                        ('vkAllocateDescriptorSets', dict(
                            device=V['dev'],
                            pAllocateInfo=st(
                                'VkDescriptorSetAllocateInfo',
                                descriptorPool=V['dp'] + 1,
                                descriptorSetCount=3,
                                pSetLayouts=[dsls[0]] * 3),
                            pDescriptorSets=dsets2))]))
                    check_live()    # baseline + 3 live sets
                    run_batches(compile_cmds([
                        ('vkResetDescriptorPool', dict(
                            device=V['dev'],
                            descriptorPool=V['dp'] + 1, flags=0))]))
                    # ot_live == model count: the pool stays live
                    # while its sets are dead again
                    check_live()
                    assert fm.live_cnt == live_base, \
                        'pool reset did not return to baseline'
                run_batches(compile_cmds([
                    ('vkAllocateDescriptorSets', dict(
                        device=V['dev'],
                        pAllocateInfo=st(
                            'VkDescriptorSetAllocateInfo',
                            descriptorPool=V['dp'] + 1,
                            descriptorSetCount=3,
                            pSetLayouts=[dsls[0]] * 3),
                        pDescriptorSets=dsets2)),
                    # destroy with the three sets live: RETIRE_KIDS
                    # sweeps them so the destroy cannot BUSY_CHILDREN
                    ('vkDestroyDescriptorPool', dict(
                        device=V['dev'], descriptorPool=V['dp'] + 1)),
                ]))
                # live_o back to baseline — the sets died with the pool
                check_live()
                run_batches(compile_cmds([
                    # re-minting the same ids under a fresh pool must
                    # succeed — a live stale entry would answer DUP
                    ('vkCreateDescriptorPool', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkDescriptorPoolCreateInfo',
                                       maxSets=3,
                                       poolSizeCount=len(psizes3),
                                       pPoolSizes=psizes3),
                        pDescriptorPool=V['dp'] + 2)),
                    ('vkAllocateDescriptorSets', dict(
                        device=V['dev'],
                        pAllocateInfo=st(
                            'VkDescriptorSetAllocateInfo',
                            descriptorPool=V['dp'] + 2,
                            descriptorSetCount=3,
                            pSetLayouts=[dsls[0]] * 3),
                        pDescriptorSets=dsets2)),
                    ('vkFreeDescriptorSets', dict(
                        device=V['dev'], descriptorPool=V['dp'] + 2,
                        descriptorSetCount=3, pDescriptorSets=dsets2)),
                    ('vkDestroyDescriptorPool', dict(
                        device=V['dev'], descriptorPool=V['dp'] + 2)),
                ]))
                check_live()

            if variant == 'maxconc':
                # G3b-i: 4096 vkCreateBuffer objects live at once —
                # the ObjTab-V virtualization target — then all
                # destroyed (free-stack reuse exercised by teardown).
                # Needs --objslots >= 4096 + the session's own entries.
                MC_N = 4096
                seg_mc = []
                for i in range(MC_N):
                    seg_mc.append(('vkCreateBuffer', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkBufferCreateInfo', size=256,
                                       usage=0x3, sharingMode=0,
                                       queueFamilyIndexCount=0,
                                       pQueueFamilyIndices=[]),
                        pBuffer=0x5F00_0000_1000 + i * 0x1000_0001)))
                note("B' maxconc: 4096 live VkBuffer objects")
                run_batches(compile_cmds(seg_mc))
                check_live()
                seg_mc = [('vkDestroyBuffer', dict(
                    device=V['dev'],
                    buffer=0x5F00_0000_1000 + i * 0x1000_0001))
                    for i in range(MC_N)]
                note("B' maxconc: destroy 4096")
                run_batches(compile_cmds(seg_mc))
                check_live()

            if variant == 'allocmany':
                # §5a G3b-iii: allocate_many shape — 10 000 live
                # VkCommandBuffer objects, object count only (nothing
                # is recorded).  Alloc/free batch at the
                # VkCommandBuffer bound of 16 ids per call; the first
                # 2 500 then free individually (RESET + O(1) unlink +
                # descriptor FREE + RETIRE per buffer) and
                # vkDestroyCommandPool sweeps the remaining 7 500
                # (DESTROY_POOL walk + RETIRE_KIDS).  Needs
                # --objslots above 10 000 plus the session's own
                # entries
                AM_N = 10000
                AM_FREE = 2500
                AM_CB0 = 0x7A00_0000_1000
                AM_CP = 0x7B00_0000_1000
                seg_am = [('vkCreateCommandPool', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkCommandPoolCreateInfo',
                                   queueFamilyIndex=0),
                    pCommandPool=AM_CP))]
                for i in range(0, AM_N, 16):
                    seg_am.append(('vkAllocateCommandBuffers', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                         commandPool=AM_CP, level=0,
                                         commandBufferCount=16),
                        pCommandBuffers=[AM_CB0 + j * 0x1000_0001
                                         for j in
                                         range(i, i + 16)])))
                note("B' allocmany: 10000 live VkCommandBuffer objects")
                run_batches(compile_cmds(seg_am))
                check_live()
                seg_am = []
                for i in range(0, AM_FREE, 16):
                    seg_am.append(('vkFreeCommandBuffers', dict(
                        device=V['dev'], commandPool=AM_CP,
                        commandBufferCount=min(16, AM_FREE - i),
                        pCommandBuffers=[AM_CB0 + j * 0x1000_0001
                                         for j in
                                         range(i,
                                               min(i + 16,
                                                   AM_FREE))])))
                note("B' allocmany: free 2500")
                run_batches(compile_cmds(seg_am))
                check_live()
                seg_am = [('vkDestroyCommandPool', dict(
                    device=V['dev'], commandPool=AM_CP))]
                note("B' allocmany: destroy pool sweeps 7500")
                run_batches(compile_cmds(seg_am))
                check_live()

            if variant == 'xstreams':
                # §6b: ExecuteCommandStreams is cursor-driven — ONE
                # record with streamCount=9 (record ~71 words, over
                # both retired limits: Streams=4 and the 40-word
                # stage).  Each stream is a complete tiny command
                # sequence ending in a reply (host EVENT commands);
                # pReplyPositions lands every stream's reply at its
                # own reply-window offset so per-stream positions
                # are exercised.
                # = the profile bound (VkCommandStreamDescriptionMESA /
                # size_t = 8): 9 decodes as APU_VN_FAULT_BOUND -> ring FATAL
                XS_N = 8
                xs_ev = [V['fen'] + 0x2400_0000 + i
                         for i in range(XS_N)]
                seg_xs = [('vkCreateEvent', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkEventCreateInfo', flags=0),
                    pEvent=xs_ev[i])) for i in range(XS_N)]
                note("B' xstreams: create 8 events")
                run_batches(compile_cmds(seg_xs))
                check_live()
                note("B' xstreams: ExecuteCommandStreams "
                     "streamCount=8")
                # dedicated ≥128 KiB reply blob so the LAST stream's
                # reply position lands at 0x10004 — rep_pos_q must
                # carry a byte offset wider than 16 bits
                XS_REP_SIZE = 0x30000
                create_blob(RES_REPLY_X, XS_REP_SIZE)
                map_blob(RES_REPLY_X)
                submit(VG_CTX_ATTACH, [RES_REPLY_X, 0], ctx=CTX_ID,
                       exp_type=VG_RESP_NODATA)
                rx = tm.rings[r0['slot']]
                sw_x = vk('vkSetReplyCommandStreamMESA',
                          pStream={'_ty': None,
                                   'resourceId': RES_REPLY_X,
                                   'offset': 0,
                                   'size': XS_REP_SIZE})
                ring_put(rx, sw_x)
                pstreams = []
                xpos = []
                for i in range(XS_N):
                    body = []
                    if i & 1:
                        w_s, a_s = vka('vkSetEvent', device=V['dev'],
                                       event=xs_ev[i])
                        rep_q.append(('vkSetEvent', a_s))
                        body += w_s
                    w_g, a_g = vka('vkGetEventStatus',
                                   device=V['dev'], event=xs_ev[i])
                    rep_q.append(('vkGetEventStatus', a_g))
                    body += w_g
                    apw((tm.blobs[RES_EXEC]['base_w'] << 2) +
                        i * 256, body)
                    pstreams.append({'_ty': None,
                                     'resourceId': RES_EXEC,
                                     'offset': i * 256,
                                     'size': len(body) * 4})
                    xpos.append(0x10004 if i == XS_N - 1 else i * 64)
                exw = vk('vkExecuteCommandStreamsMESA',
                         streamCount=XS_N, pStreams=pstreams,
                         pReplyPositions=xpos,
                         dependencyCount=0, pDependencies=[],
                         flags=0)
                ring_put(rx, exw)
                tail_store(rx)
                tm.drain_ring(rx, fm, ses, log)
                wait_head(r0['slot'])
                flush_replies()
                check_live()

            if variant == 'submit101':
                # §5a G3b-iii chunked submission: the CTS
                # trim_command_pool shape — 100 CBs + feedback = 101
                # buffers in ONE VkSubmitInfo.  vnfront walks the
                # whole pCommandBuffers blob and pushes one executor
                # record per <=4 resolved buffers; only the last
                # chunk carries the fence.  Each CB records a
                # CmdSetEvent on one of 10 shared events
                # (bufferNdx % 10 like the test); every event must
                # reply SET afterwards or a chunk was dropped.
                S1_N = 101
                s1_ev = [V['fen'] + 0x2600_0000 + i for i in range(10)]
                s1_cb = [0x7E00_0000_1000 + i * 0x1000_0001
                         for i in range(S1_N)]
                s1_fen = V['fen'] + 2
                seg_s1 = [('vkCreateEvent', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkEventCreateInfo', flags=0),
                    pEvent=s1_ev[i])) for i in range(10)]
                seg_s1.append(('vkCreateFence', dict(
                    device=V['dev'],
                    pCreateInfo=st('VkFenceCreateInfo', flags=0),
                    pFence=s1_fen)))
                for i in range(0, S1_N, 16):
                    seg_s1.append(('vkAllocateCommandBuffers', dict(
                        device=V['dev'],
                        pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                         commandPool=V['cp'], level=0,
                                         commandBufferCount=min(
                                             16, S1_N - i)),
                        pCommandBuffers=[
                            s1_cb[j] for j in
                            range(i, min(i + 16, S1_N))])))
                for i in range(S1_N):
                    seg_s1 += [
                        ('vkBeginCommandBuffer', dict(
                            commandBuffer=s1_cb[i],
                            pBeginInfo=st('VkCommandBufferBeginInfo',
                                          flags=0,
                                          pInheritanceInfo=None))),
                        ('vkCmdSetEvent', dict(
                            commandBuffer=s1_cb[i],
                            event=s1_ev[i % 10], stageMask=0x800)),
                        ('vkEndCommandBuffer', dict(
                            commandBuffer=s1_cb[i])),
                    ]
                seg_s1.append(('vkQueueSubmit', dict(
                    queue=V['queue'], submitCount=1,
                    pSubmits=[st(
                        'VkSubmitInfo', waitSemaphoreCount=0,
                        pWaitSemaphores=[], pWaitDstStageMask=[],
                        commandBufferCount=S1_N,
                        pCommandBuffers=s1_cb,
                        signalSemaphoreCount=0,
                        pSignalSemaphores=[])],
                    fence=s1_fen)))
                seg_s1 += [
                    ('vkDeviceWaitIdle', dict(device=V['dev'])),
                    ('vkWaitForFences', dict(
                        device=V['dev'], fenceCount=1,
                        pFences=[s1_fen], waitAll=1,
                        timeout=0xFFFFFFFFFFFFFFFF)),
                ]
                note("B' submit101: 101 CBs, chunked submit, "
                     "10 shared events")
                run_batches(compile_cmds(seg_s1))
                check_live()
                seg_s1 = [('vkGetEventStatus', dict(
                    device=V['dev'], event=s1_ev[i]))
                          for i in range(10)]
                note("B' submit101: all 10 events must reply SET")
                run_batches(compile_cmds(seg_s1))
                seg_s1 = [('vkDestroyEvent', dict(
                    device=V['dev'], event=s1_ev[i]))
                          for i in range(10)]
                seg_s1.append(('vkDestroyFence', dict(
                    device=V['dev'], fence=s1_fen)))
                for i in range(0, S1_N, 16):
                    seg_s1.append(('vkFreeCommandBuffers', dict(
                        device=V['dev'], commandPool=V['cp'],
                        commandBufferCount=min(16, S1_N - i),
                        pCommandBuffers=[
                            s1_cb[j] for j in
                            range(i, min(i + 16, S1_N))])))
                note("B' submit101: teardown")
                run_batches(compile_cmds(seg_s1))
                check_live()

            if variant == 'rerec':
                # §6.1 implicit reset: re-BEGIN the SAME command buffer
                # after its submission retired — the CTS device-local
                # readback shape.  The cb sits EXECUTABLE (cmdexec
                # StCbRes restored it) or briefly PENDING (ffb slot
                # wake raced the restore); a stale-PENDING rejection
                # strands every record on INVALID marks and the
                # resubmit drops the cb — the fill below never lands.
                rr_pat = 0x5EC0_5EC0
                rr_ob = vec['outs'][0]['bind_idx']
                seg_rr = [
                    ('vkBeginCommandBuffer', dict(
                        commandBuffer=V['cb'],
                        pBeginInfo=st('VkCommandBufferBeginInfo',
                                      flags=0,
                                      pInheritanceInfo=None))),
                    ('vkCmdFillBuffer', dict(
                        commandBuffer=V['cb'], dstBuffer=bufs[rr_ob],
                        dstOffset=0, size=16, data=rr_pat)),
                    ('vkEndCommandBuffer', dict(commandBuffer=V['cb'])),
                    ('vkCreateFence', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkFenceCreateInfo', flags=0),
                        pFence=V['fen'] + 1)),
                    ('vkQueueSubmit', dict(
                        queue=V['queue'], submitCount=1,
                        pSubmits=[st(
                            'VkSubmitInfo', waitSemaphoreCount=0,
                            pWaitSemaphores=[], pWaitDstStageMask=[],
                            commandBufferCount=1,
                            pCommandBuffers=[V['cb']],
                            signalSemaphoreCount=0,
                            pSignalSemaphores=[])],
                        fence=V['fen'] + 1)),
                    ('vkDeviceWaitIdle', dict(device=V['dev'])),
                    ('vkWaitForFences', dict(
                        device=V['dev'], fenceCount=1,
                        pFences=[V['fen'] + 1], waitAll=1,
                        timeout=0xFFFFFFFFFFFFFFFF)),
                ]
                note("B' rerec: implicit-reset re-record + resubmit")
                run_batches(compile_cmds(seg_rr))
                base_b = blob_base[rr_ob]
                W(TP_CHECK, CK_APR, 4, base_b)
                for j in range(4):
                    rec(EK_APRCHK, base_b + 4 * j, rr_pat, rr_pat, 0)
                note("B' gates: rerec fill 4 words")

            if variant == 'cbpoolreset':
                # §5a G3b-iii: vkResetCommandPool then reuse — the
                # CTS pool_reset_reuse shape.  RESET_POOL streams the
                # chained descriptors (chains freed, SECONDARY kept),
                # vnfront clears each buffer's state; the same cb then
                # re-BEGINs, records, and resubmits.
                pr_pat = 0xC0DE_5EE5
                pr_ob = vec['outs'][0]['bind_idx']
                seg_pr = [
                    ('vkResetCommandPool', dict(
                        device=V['dev'], commandPool=V['cp'],
                        flags=0)),
                    ('vkBeginCommandBuffer', dict(
                        commandBuffer=V['cb'],
                        pBeginInfo=st('VkCommandBufferBeginInfo',
                                      flags=0,
                                      pInheritanceInfo=None))),
                    ('vkCmdFillBuffer', dict(
                        commandBuffer=V['cb'], dstBuffer=bufs[pr_ob],
                        dstOffset=0, size=16, data=pr_pat)),
                    ('vkEndCommandBuffer', dict(commandBuffer=V['cb'])),
                    ('vkCreateFence', dict(
                        device=V['dev'],
                        pCreateInfo=st('VkFenceCreateInfo', flags=0),
                        pFence=V['fen'] + 1)),
                    ('vkQueueSubmit', dict(
                        queue=V['queue'], submitCount=1,
                        pSubmits=[st(
                            'VkSubmitInfo', waitSemaphoreCount=0,
                            pWaitSemaphores=[], pWaitDstStageMask=[],
                            commandBufferCount=1,
                            pCommandBuffers=[V['cb']],
                            signalSemaphoreCount=0,
                            pSignalSemaphores=[])],
                        fence=V['fen'] + 1)),
                    ('vkDeviceWaitIdle', dict(device=V['dev'])),
                    ('vkWaitForFences', dict(
                        device=V['dev'], fenceCount=1,
                        pFences=[V['fen'] + 1], waitAll=1,
                        timeout=0xFFFFFFFFFFFFFFFF)),
                ]
                note("B' cbpoolreset: pool reset + rerecord + resubmit")
                run_batches(compile_cmds(seg_pr))
                base_b = blob_base[pr_ob]
                W(TP_CHECK, CK_APR, 4, base_b)
                for j in range(4):
                    rec(EK_APRCHK, base_b + 4 * j, pr_pat, pr_pat, 0)
                note("B' gates: cbpoolreset fill 4 words")

            # ---- segment C: reverse-order teardown -------------------- #
            seg_c = [
                # lostbuf already destroyed V['fen'] in the
                # fence-recycle arm above; tear down the replacement
                ('vkDestroyFence', dict(device=V['dev'],
                                        fence=V['fen'] + 1
                                        if variant == 'lostbuf'
                                        else V['fen'])),
                ('vkFreeCommandBuffers', dict(
                    device=V['dev'], commandPool=V['cp'],
                    commandBufferCount=1, pCommandBuffers=[V['cb']])),
                ('vkDestroyCommandPool', dict(
                    device=V['dev'], commandPool=V['cp'])),
            ]
            if variant != 'deadpool':
                # deadpool already destroyed the pool (and its sets
                # with it) before the submit
                seg_c += [
                    ('vkFreeDescriptorSets', dict(
                        device=V['dev'], descriptorPool=V['dp'],
                        descriptorSetCount=nsets,
                        pDescriptorSets=dsets)),
                    ('vkDestroyDescriptorPool', dict(
                        device=V['dev'], descriptorPool=V['dp'])),
                ]
            seg_c += [
                ('vkDestroyPipeline', dict(
                    device=V['dev'],
                    pipeline=pipe_h[pi]))
                for pi in range(nmods)]
            seg_c.append(('vkDestroyPipelineLayout', dict(
                device=V['dev'], pipelineLayout=V['pl'])))
            for k in range(nsets):
                seg_c.append(('vkDestroyDescriptorSetLayout', dict(
                    device=V['dev'], descriptorSetLayout=dsls[k])))
            if variant == 'immutable_copy':
                for layout in copy_layouts:
                    seg_c.append(('vkDestroyDescriptorSetLayout', dict(
                        device=V['dev'], descriptorSetLayout=layout)))
                seg_c.append(('vkDestroySampler', dict(
                    device=V['dev'], sampler=copy_sampler)))
            if variant in ('layoutmix', 'dslcompat'):
                seg_c.append(('vkDestroyDescriptorSetLayout', dict(
                    device=V['dev'],
                    descriptorSetLayout=V['dsl'] + 4)))
            if variant == 'emptylayout':
                seg_c.append(('vkDestroyDescriptorSetLayout', dict(
                    device=V['dev'], descriptorSetLayout=V['dsl'] + 32)))
            if variant == 'modres':
                # module 5 already RETIRE_LAZY'd above; the rest die
                # here after their pipelines' UNPINs
                for m in range(nmods):
                    if m == 5:
                        continue
                    seg_c.append(('vkDestroyShaderModule', dict(
                        device=V['dev'],
                        shaderModule=sm_h[m])))
            elif variant != 'modgone':
                seg_c.append(('vkDestroyShaderModule', dict(
                    device=V['dev'], shaderModule=V['sm'])))
            for i in range(len(bufs)):
                if i < n_bind and 'img' in vec['binds'][i]:
                    # §12.3 C/5b: image binds never minted a buffer
                    if i in smps:
                        seg_c.append(('vkDestroySampler', dict(
                            device=V['dev'], sampler=smps[i])))
                    seg_c += [('vkDestroyImageView', dict(
                        device=V['dev'], imageView=views[i])),
                              ('vkDestroyImage', dict(
                                  device=V['dev'], image=imgs[i]))]
                elif variant == 'lostbuf' and i == 0:
                    pass
                else:
                    seg_c.append(('vkDestroyBuffer', dict(
                        device=V['dev'], buffer=bufs[i])))
                seg_c.append(('vkFreeMemory', dict(
                    device=V['dev'], memory=mems[i])))
            if variant == 'memsplit':
                seg_c += [('vkFreeMemory', dict(device=V['dev'],
                                               memory=mems[-2])),
                          ('vkFreeMemory', dict(device=V['dev'],
                                                memory=mems[-1]))]
            if clr_b is not None:
                seg_c += [
                    ('vkDestroyImage', dict(device=V['dev'],
                                            image=cl_img)),
                    ('vkFreeMemory', dict(device=V['dev'],
                                          memory=cl_imem)),
                    ('vkDestroyBuffer', dict(device=V['dev'],
                                             buffer=cl_sbuf)),
                    ('vkDestroyBuffer', dict(device=V['dev'],
                                             buffer=cl_rbuf)),
                    ('vkFreeMemory', dict(device=V['dev'],
                                          memory=cl_smem)),
                    ('vkFreeMemory', dict(device=V['dev'],
                                          memory=cl_rmem)),
                ]
            seg_c += [('vkDestroyDevice', dict(device=V['dev'])),
                      ('vkDestroyInstance', dict(instance=V['inst']))]
            note("B' segment C: teardown")
            run_batches(compile_cmds(seg_c))

            # memory-backed blobs: unref frees the resource only
            for i in range(len(blob_base)):
                if blob_base[i] is None:
                    continue    # unbacked: no blob was created
                submit(VG_RESOURCE_UNREF, [RES_BLOB0 + i, 0],
                       ctx=CTX_ID, exp_type=VG_RESP_NODATA)
                tm.blobs.pop(RES_BLOB0 + i)
            if variant == 'memsplit':
                for rid in (RES_BLOB0 + 8, RES_BLOB0 + 9):
                    submit(VG_RESOURCE_UNREF, [rid, 0], ctx=CTX_ID,
                           exp_type=VG_RESP_NODATA)
                    tm.blobs.pop(rid)
            # §12.3 3d-d: the evict/readback-fill blobs — memory-backed
            # blobs free nothing (the memory owns the extent); the
            # window fills are already gone on evict_full
            for rid in (RES_EVICT, RES_F):
                if rid in tm.blobs:
                    submit(VG_RESOURCE_UNREF, [rid, 0], ctx=CTX_ID,
                           exp_type=VG_RESP_NODATA)
                    tm.blobs.pop(rid)

        if variant == 'ctxkill_reuse':
            # ---- §12.3 5b-r2 C: ctx-kill ring retirement + reuse ----- #
            # Stock path: the kernel closes the Venus DRM fd and vgctl
            # emits CTX_DESTROY -- ring0 AND ring1 are still live (no
            # vkDestroyRingMESA).  vnpump must retire both with no
            # status write and no head publication, and ctx5 must be
            # able to claim ring0's exact shmem window and run the same
            # compute bit-exactly.  The aperture guard makes any device
            # write outside the armed allow-list a hard failure:
            #   phase 1 (kill -> ctx5's ring claim): nothing may write
            #   phase 2 (ctx5's run): private arena + mapped extents
            #   phase 3 (ctx5's kill -> end): nothing again
            assert not any('img' in b for b in vec['binds']), \
                'ctxkill_reuse wants a buffer-only shvec'
            CTX5 = 5
            RING0B_H = 0x200
            RES5 = 300
            note('D/ctxkill: arm guard; CTX_DESTROY ctx4 with '
                 'ring0+ring1 live')
            W(TP_APGUARD, 0)
            submit(VG_CTX_DESTROY, [], ctx=CTX_ID,
                   exp_type=VG_RESP_NODATA)
            tm.kill_ctx(CTX_ID)
            fm.reset_ctx(CTX_ID)
            tm.ctxs.pop(CTX_ID)
            delay(8192)             # a stale write could only land here

            note('D/ctxkill: ctx5 bring-up on the shared resources')
            tm.ctxs[CTX5] = {'id': CTX5}
            fm.ctx = CTX5
            submit(VG_CTX_CREATE,
                   [len(nmb) - 1, VG_CAPSET_VENUS] + name_words,
                   ctx=CTX5, exp_type=VG_RESP_NODATA)
            submit(VG_CTX_ATTACH, [RES_REPLY, 0], ctx=CTX5,
                   exp_type=VG_RESP_NODATA)
            # guest zeroes the reused window's ring control block; the
            # device-side page was never freed (blob-owned)
            apw(tm.blobs[RES_RING0]['base_w'] << 2,
                [0] * (RING_BUF_OFF // 4))

            def guard_arm():
                """Allow-list: private arena + every mapped extent."""
                rs = [(VGP_GUEST_BYTES, AP_WORDS * 4 - VGP_GUEST_BYTES)]
                rs += [(b['base_w'] << 2, b['size'])
                       for b in tm.blobs.values() if b['mapped']]
                co = []
                for lo, sz in sorted(rs):
                    if co and lo <= co[-1][0] + co[-1][1]:
                        co[-1] = (co[-1][0],
                                  max(co[-1][1],
                                      lo + sz - co[-1][0]))
                    else:
                        co.append((lo, sz))
                assert len(co) <= APGUARD_MAX, co
                W(TP_APGUARD, len(co))
                for lo, sz in co:
                    W(lo & 0xFFFFFFFF, (lo >> 32) & 0xFFFFFFFF,
                      sz & 0xFFFFFFFF)

            # arm before the claim: the only new writes allowed are
            # into already-mapped extents or the private arena
            guard_arm()
            note('D/ctxkill: ctx5 CreateRing claims ring0 window')
            rc5 = vk('vkCreateRingMESA', ring=RING0B_H,
                     pCreateInfo={'_ty': None,
                                  'sType': 'VK_STRUCTURE_TYPE_RING_'
                                  'CREATE_INFO_MESA',
                                  'pNext': [], 'flags': 0,
                                  'resourceId': RES_RING0, 'offset': 0,
                                  'size': ring0_sz,
                                  'idleTimeout': 1_000_000,
                                  'headOffset': RING_HEAD_OFF,
                                  'tailOffset': RING_TAIL_OFF,
                                  'statusOffset': RING_STATUS_OFF,
                                  'bufferOffset': RING_BUF_OFF,
                                  'bufferSize': ring0_sz - RING_BUF_OFF,
                                  'extraOffset': ring0_sz,
                                  'extraSize': 0})
            assert not execbuf(rc5, ctx=CTX5), 'ctx5 ring create failed'
            rB = tm.rings[tm.ring_of[(CTX5, RING0B_H)]]
            ring_bind_guest(rB['slot'])
            r = rB
            W(TP_CHECK, CK_STATUS, rB['slot'], 0)
            rec(EK_STATUS, rB['slot'], RING_ALIVE)

            # ---- ctx5 segment: device + buffers + memory ------------- #
            V5 = {k: v + 0x0800_0000 for k, v in V.items()}
            bufs5 = [v + 0x0800_0000 for v in bufs]
            mems5 = [v + 0x0800_0000 for v in mems]
            dsls5 = [v + 0x0800_0000 for v in dsls]
            dsets5 = [v + 0x0800_0000 for v in dsets]
            seg_b1 = [
                ('vkCreateInstance', dict(pInstance=V5['inst'])),
                ('vkEnumeratePhysicalDevices', dict(
                    instance=V5['inst'], pPhysicalDeviceCount=1,
                    pPhysicalDevices=[V5['pd']])),
                ('vkCreateDevice', dict(
                    physicalDevice=V5['pd'],
                    pCreateInfo=st(
                        'VkDeviceCreateInfo', queueCreateInfoCount=1,
                        pQueueCreateInfos=[st(
                            'VkDeviceQueueCreateInfo',
                            queueFamilyIndex=0, queueCount=1,
                            pQueuePriorities=[0x3F800000])],
                        pEnabledFeatures=None, enabledExtensionCount=0,
                        ppEnabledExtensionNames=[],
                        enabledLayerCount=0,
                        ppEnabledLayerNames=[]),
                    pDevice=V5['dev'])),
                ('vkGetDeviceQueue', dict(
                    device=V5['dev'], queueFamilyIndex=0,
                    queueIndex=0, pQueue=V5['queue'])),
            ]
            for i, b in enumerate(vec['binds']):
                seg_b1 += [
                    ('vkCreateBuffer', dict(
                        device=V5['dev'],
                        pCreateInfo=st('VkBufferCreateInfo',
                                       size=b['size'], usage=0x61,
                                       sharingMode=0,
                                       queueFamilyIndexCount=0,
                                       pQueueFamilyIndices=[]),
                        pBuffer=bufs5[i])),
                    ('vkGetBufferMemoryRequirements', dict(
                        device=V5['dev'], buffer=bufs5[i],
                        pMemoryRequirements=st(
                            'VkMemoryRequirements'))),
                    ('vkAllocateMemory', dict(
                        device=V5['dev'],
                        pAllocateInfo=st('VkMemoryAllocateInfo',
                                         allocationSize=b['size'],
                                         memoryTypeIndex=0, pNext=[]),
                        pMemory=mems5[i])),
                    ('vkBindBufferMemory', dict(
                        device=V5['dev'], buffer=bufs5[i],
                        memory=mems5[i], memoryOffset=0)),
                ]
            seg_b1 += [('vkCreateShaderModule', dict(
                device=V5['dev'],
                pCreateInfo=st('VkShaderModuleCreateInfo',
                               codeSize=len(vec['spv']) * 4,
                               pCode=vec['spv']),
                pShaderModule=V5['sm']))]
            for k, s in enumerate(setnos):
                seg_b1 += [('vkCreateDescriptorSetLayout', dict(
                    device=V5['dev'],
                    pCreateInfo=st(
                        'VkDescriptorSetLayoutCreateInfo',
                        bindingCount=len(srows[s]),
                        pBindings=[st(
                            'VkDescriptorSetLayoutBinding',
                            binding=r['binding'],
                            descriptorCount=r['count'],
                            descriptorType=r['kind'],
                            stageFlags=0x20, pImmutableSamplers=[])
                            for r in srows[s]]),
                    pSetLayout=dsls5[k]))]
            seg_b1 += [
                ('vkCreatePipelineLayout', dict(
                    device=V5['dev'],
                    pCreateInfo=st('VkPipelineLayoutCreateInfo',
                                   setLayoutCount=nsets,
                                   pSetLayouts=dsls5,
                                   pushConstantRangeCount=(
                                       1 if vec['push'] else 0),
                                   pPushConstantRanges=[st(
                                       'VkPushConstantRange',
                                       stageFlags=0x20, offset=0,
                                       size=len(vec['push']) * 4)]
                                   if vec['push'] else []),
                    pPipelineLayout=V5['pl'])),
                ('vkCreateComputePipelines', dict(
                    device=V5['dev'], pipelineCache=0,
                    createInfoCount=1,
                    pCreateInfos=[st(
                        'VkComputePipelineCreateInfo', flags=0,
                        stage=st('VkPipelineShaderStageCreateInfo',
                                 stage=0x20, module=V5['sm'],
                                 pName='main',
                                 pSpecializationInfo=None),
                        layout=V5['pl'], basePipelineHandle=0,
                        basePipelineIndex=-1)],
                    pPipelines=[V5['pipe']])),
            ]
            note('D/ctxkill: ctx5 device+buffers through its ring')
            run_batches(compile_cmds(seg_b1))
            blob5_base = [None] * n_bind
            for i, b in enumerate(vec['binds']):
                base_b = create_blob_mem(RES5 + i, b['size'],
                                         mems5[i], ctx=CTX5)
                assert base_b is not None, 'ctx5 blob refused'
                blob5_base[i] = map_blob(RES5 + i, ctx=CTX5)
            for i in range(n_bind):
                apw(blob5_base[i], list(vec['inits'][i]))

            # re-arm with the newly-mapped extents, then run the same
            # compute bit-exactly through ctx5's ring
            guard_arm()
            upd5_w = [st(
                'VkWriteDescriptorSet',
                dstSet=dsets5[setnos.index(b['set'])],
                dstBinding=b['binding'], dstArrayElement=b['idx'],
                descriptorCount=1,
                descriptorType=((b.get('kind', 0)
                                 if b.get('kind', 0) in (8, 9) else 9)
                                if b.get('dyn') else 7),
                pImageInfo=[], pTexelBufferView=[],
                pBufferInfo=[st('VkDescriptorBufferInfo',
                                buffer=bufs5[i], offset=0,
                                range=b['size'])])
                for i, b in enumerate(vec['binds'])]
            seg_b2 = [
                ('vkCreateDescriptorPool', dict(
                    device=V5['dev'],
                    pCreateInfo=st('VkDescriptorPoolCreateInfo',
                                   maxSets=nsets,
                                   poolSizeCount=len(psizes),
                                   pPoolSizes=psizes),
                    pDescriptorPool=V5['dp'])),
                ('vkAllocateDescriptorSets', dict(
                    device=V5['dev'],
                    pAllocateInfo=st('VkDescriptorSetAllocateInfo',
                                     descriptorPool=V5['dp'],
                                     descriptorSetCount=nsets,
                                     pSetLayouts=dsls5),
                    pDescriptorSets=dsets5)),
                ('vkUpdateDescriptorSets', dict(
                    device=V5['dev'],
                    descriptorWriteCount=len(upd5_w),
                    pDescriptorWrites=upd5_w,
                    descriptorCopyCount=0, pDescriptorCopies=[])),
                ('vkCreateCommandPool', dict(
                    device=V5['dev'],
                    pCreateInfo=st('VkCommandPoolCreateInfo',
                                   queueFamilyIndex=0),
                    pCommandPool=V5['cp'])),
                ('vkAllocateCommandBuffers', dict(
                    device=V5['dev'],
                    pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                     commandPool=V5['cp'], level=0,
                                     commandBufferCount=1),
                    pCommandBuffers=[V5['cb']])),
                ('vkBeginCommandBuffer', dict(
                    commandBuffer=V5['cb'],
                    pBeginInfo=st('VkCommandBufferBeginInfo', flags=0,
                                  pInheritanceInfo=None))),
                ('vkCmdBindPipeline', dict(
                    commandBuffer=V5['cb'], pipelineBindPoint=1,
                    pipeline=V5['pipe'])),
                ('vkCmdBindDescriptorSets', dict(
                    commandBuffer=V5['cb'], pipelineBindPoint=1,
                    layout=V5['pl'], firstSet=0,
                    descriptorSetCount=nsets,
                    pDescriptorSets=dsets5,
                    dynamicOffsetCount=len(vec['dyn_off']),
                    pDynamicOffsets=[d['off']
                                     for d in vec['dyn_off']])),
                ] + ([('vkCmdPushConstants', dict(
                    commandBuffer=V5['cb'], layout=V5['pl'],
                    stageFlags=0x20, offset=0,
                    size=len(vec['push']) * 4,
                    pValues=b''.join(struct.pack('<I', w)
                                     for w in vec['push'])))]
                    if vec['push'] else []) + [
                ('vkCmdDispatch', dict(
                    commandBuffer=V5['cb'], groupCountX=vec['gx'],
                    groupCountY=vec['gy'], groupCountZ=vec['gz'])),
                ('vkEndCommandBuffer', dict(commandBuffer=V5['cb'])),
                ('vkCreateFence', dict(
                    device=V5['dev'],
                    pCreateInfo=st('VkFenceCreateInfo', flags=0),
                    pFence=V5['fen'])),
                ('vkQueueSubmit', dict(
                    device=V5['dev'], queue=V5['queue'], submitCount=1,
                    pSubmits=[st(
                        'VkSubmitInfo', waitSemaphoreCount=0,
                        pWaitSemaphores=[], pWaitDstStageMask=[],
                        commandBufferCount=1,
                        pCommandBuffers=[V5['cb']],
                        signalSemaphoreCount=0,
                        pSignalSemaphores=[])],
                    fence=V5['fen'])),
                ('vkDeviceWaitIdle', dict(device=V5['dev'])),
                ('vkWaitForFences', dict(
                    device=V5['dev'], fenceCount=1,
                    pFences=[V5['fen']], waitAll=1,
                    timeout=0xFFFFFFFFFFFFFFFF)),
                ('vkGetFenceStatus', dict(device=V5['dev'],
                                          fence=V5['fen'])),
            ]
            note('D/ctxkill: ctx5 descriptors+dispatch through its ring')
            run_batches(compile_cmds(seg_b2))

            # gates: bit-exact model/oracle readback on ctx5's extents
            for o in vec['outs']:
                k = o['bind_idx']
                base_b = blob5_base[k]
                nw = o['size'] // 4
                W(TP_CHECK, CK_APR, nw, base_b)
                for j in range(nw):
                    rec(EK_APRCHK, base_b + 4 * j,
                        o['model'][j], o['oracle'][j], o['cls'][j])
            note('D/ctxkill: ctx5 output gates (%d outs)'
                 % len(vec['outs']))

            # ---- ctx5 teardown: nothing may write after its kill ---- #
            note('D/ctxkill: ctx5 blob unrefs, then final kill')
            for i in range(n_bind):
                b = tm.blobs.pop(RES5 + i)
                tm.ap_free(b['base_w'], b['size'])
                submit(VG_RESOURCE_UNREF, [RES5 + i, 0], ctx=CTX5,
                       exp_type=VG_RESP_NODATA)
            eb = tm.blobs.pop(RES_EXEC)
            tm.ap_free(eb['base_w'], EXEC_SIZE)
            submit(VG_RESOURCE_UNREF, [RES_EXEC, 0], ctx=CTX5,
                   exp_type=VG_RESP_NODATA)
            for rid in (RES_REPLY, RES_RING1, RES_RELOC):
                b = tm.blobs.pop(rid)
                tm.ap_free(b['base_w'], b['size'])
                submit(VG_RESOURCE_UNREF, [rid, 0], ctx=CTX5,
                       exp_type=VG_RESP_NODATA)
            W(TP_APGUARD, 0)        # phase 3: silence again
            submit(VG_CTX_DESTROY, [], ctx=CTX5,
                   exp_type=VG_RESP_NODATA)
            tm.kill_ctx(CTX5)
            fm.reset_ctx(CTX5)
            tm.ctxs.pop(CTX5)
            delay(8192)
            b = tm.blobs.pop(RES_RING0)
            tm.ap_free(b['base_w'], b['size'])
            submit(VG_RESOURCE_UNREF, [RES_RING0, 0], ctx=CTX5,
                   exp_type=VG_RESP_NODATA)
            check_live()
            note('ctxkill teardown complete')
        else:
            note('D RESOURCE_UNREF exec blob, CTX_DESTROY ctx=4 -> live 0')
            eb = tm.blobs.pop(RES_EXEC)
            tm.ap_free(eb['base_w'], EXEC_SIZE)
            submit(VG_RESOURCE_UNREF, [RES_EXEC, 0], ctx=CTX_ID,
                   exp_type=VG_RESP_NODATA)
            # blob-owned pages drain only through UNREF (CTX_DESTROY does
            # not free them); ring0's blob goes last, after the ring dies
            for rid in (RES_REPLY, RES_RING1, RES_RELOC):
                b = tm.blobs.pop(rid)
                tm.ap_free(b['base_w'], b['size'])
                submit(VG_RESOURCE_UNREF, [rid, 0], ctx=CTX_ID,
                       exp_type=VG_RESP_NODATA)
            dr0 = vk('vkDestroyRingMESA', ring=RING0_H)
            assert not execbuf(dr0), 'ring0 destroy failed'
            b = tm.blobs.pop(RES_RING0)
            tm.ap_free(b['base_w'], b['size'])
            submit(VG_RESOURCE_UNREF, [RES_RING0, 0], ctx=CTX_ID,
                   exp_type=VG_RESP_NODATA)
            submit(VG_CTX_DESTROY, [], ctx=CTX_ID,
                   exp_type=VG_RESP_NODATA)
            tm.blobs.clear()
            tm.ctxs.clear()
            fm.reset_ctx(CTX_ID)
            check_live()
            note('compute teardown complete')

        W(TP_END)
        insts = []
        for (name, a), (_n, out) in zip(rep_q, tm.exec_log):
            assert name == _n, '%s vs %s' % (name, _n)
            insts.append({'cmd': name, 'i': len(insts), 'targs': a,
                          'rep': out['rep'], 'result': out['result'],
                          'ty': supported[name], 'exec_w': []})
        doc['reply_insts'] = insts
        return tape, exp, doc

    # ------------------------------------------------------------------ #
    # Phase B'': G1c graphics session (ue_gpos_tri_1)                      #
    #                                                                     #
    # First end-to-end triangle: image + view + render pass +            #
    # framebuffer + VS/FS modules + pipeline layout + graphics pipeline  #
    # + vertex buffer -> BeginRP(CLEAR) / BindPipeline(G) / BindVB /     #
    # viewport / scissor / Draw(3) / EndRP / barrier / CopyImageToBuffer #
    # -> readback gate against the integer-pipeline reference raster.    #
    # ------------------------------------------------------------------ #
    if gfx is not None:
        def st(tyname, **kw):
            a = gen.gen_struct(model.reg.type_table[tyname])
            a.update(kw)
            return a

        def f32b(f):
            return struct.unpack('<I', struct.pack('<f', f))[0]

        spvd = G.TOOLS / 'shader' / 'corpus'
        is_blend = 'blend' in gfx
        # logicOp: is_lop + lop_op select the VkLogicOp code.  'lopx' is
        # the committed XOR(6) short token; the lop<l> table covers the
        # rest (longest-suffix match avoids 'lopor' eating 'loporinv').
        lop_op = None
        for _tok, _op in (('lopset', 15), ('lopnand', 14), ('loporinv', 13),
                          ('lopinv2', 12), ('loporrev', 11), ('lopinvert', 10),
                          ('lopequiv', 9), ('lopnor', 8), ('lopor', 7),
                          ('lopxor', 6), ('lopx', 6), ('lopnoop', 5),
                          ('lopandinv', 4), ('lopcopy', 3), ('lopandrev', 2),
                          ('lopand', 1), ('lopclear', 0)):
            if _tok in gfx:
                lop_op = _op
                break
        is_lop = lop_op is not None
        # blendOp: is_bop + bop_op select the VkBlendOp.  ONE/ONE factors
        # make result = clamp(src OP dst) on every channel; constant COL
        # src + clear dst give each op a distinct UNORM8 word.
        bop_op = None
        for _tok, _op in (('boprsub', 2), ('bopsub', 1), ('bopadd', 0),
                          ('bopmin', 3), ('bopmax', 4)):
            if _tok in gfx:
                bop_op = _op
                break
        is_bop = bop_op is not None
        # blendFactor: is_bfac + bfac_(sf_c,df_c,sf_a,df_a) select the
        # VkBlendFactor colour and alpha pairs independently (op stays
        # ADD).  Colour and alpha factors are separate VkBlendFactor
        # fields: SRC_ALPHA_SATURATE(10) is colour-only and the
        # CONSTANT_*(11-14) factors read blendConstants, so a single
        # shared (sf,df) pair cannot express them.  Existing tokens keep
        # sf_a=sf_c / df_a=df_c; _BLC feeds both the emitted
        # blendConstants[4] words and the oracle's constant operands.
        _BLC = (0.875, 0.625, 0.375, 0.125)   # f32-exact k/8, distinct from COL/_dst
        bfac = None
        for _tok, _sfc, _dfc, _sfa, _dfa in (
                ('bfacdst', 4, 1, 4, 1), ('bfacsrc', 2, 1, 2, 1),
                ('bfacdc', 4, 4, 4, 4), ('bfacsc', 2, 2, 2, 2),
                ('bfomsc', 3, 1, 3, 1), ('bfacal', 6, 8, 6, 8),
                ('bfomdc', 5, 1, 5, 1), ('bfomsa', 7, 1, 7, 1),
                ('bfomda', 9, 1, 9, 1), ('bfzero', 0, 1, 0, 1),
                ('bfacsat', 10, 1, 6, 7), ('bfaccc', 11, 1, 13, 1),
                ('bfac1mcc', 12, 1, 14, 1)):
            if _tok in gfx:
                bfac = (_sfc, _dfc, _sfa, _dfa)
                break
        is_bfac = bfac is not None
        is_bfac_const = is_bfac and any(f in (11, 12, 13, 14) for f in bfac)
        # colourWriteMask: is_cwm + cwm_mask select the VkColorComponentFlags
        # write mask on the blend attachment (bit c gates channel c:
        # R=1,G=2,B=4,A=8).  cwm sessions reuse the is_bop ONE/ONE ADD base so
        # pColorBlendState is emitted; masked channels keep the dst/clear byte.
        is_cwm = 'cwm' in gfx
        # bgra: B8G8R8A8_UNORM attachment (vkfmt 44) stores the same four
        # UNORM8 channels with bytes 0/2 exchanged vs logical RGBA order;
        # the sw() permute is applied to exp_img after all channel-order
        # blend/mask logic, to covered and clear words alike.
        is_bgra = 'bgra' in gfx
        # srgb: R8G8B8A8_SRGB (vkfmt 43) / B8G8R8A8_SRGB (vkfmt 50 with
        # bgra) attachment — RGB channels store sRGB-encoded (u12 linear
        # -> APU_SRGB_ENC), alpha stays linear UNORM8; the blend dst
        # decode is TO_LIN16*K16.  Only the is_bop path is adapted.
        is_srgb = 'srgb' in gfx
        # bloff: blendEnable=0 on the is_bop base — pColorBlendState is
        # still emitted (state transports) but blending is bypassed, so
        # the covered pixel is the src vcol packed UNORM8, not src OP dst.
        is_bloff = 'bloff' in gfx
        # a2o: alphaToOneEnable — VkPipelineMultisampleStateCreateInfo is
        # emitted (rasterizationSamples=1, the rest off) so the fragment
        # writeback stores alpha=1.0 regardless of the FS output alpha.
        # Rides the is_bloff base so blending stays off and the covered
        # pixel is the raw FS colour — the alpha channel is the only
        # observable delta.
        is_a2o = 'a2o' in gfx
        # a2c: alphaToCoverageEnable — VkPipelineMultisampleStateCreateInfo
        # alphaToCoverageEnable=1.  Only meaningful on a multisampled
        # attachment (is_msaa); the oracle ANDs the frag-alpha sample mask
        # into the per-sample coverage before the resolve box-average.
        is_a2c = 'a2c' in gfx
        # r32f: R32_SFLOAT colour attachment (vkfmt 100, device fmt 7) —
        # the raw32 single-word store of res_q[0], no UNORM, no clamp.
        # Only the blend-disabled is_bloff path is adapted (covered px =
        # f32b(_v[0]), uncovered = f32b(0.25)); every other path raises.
        is_r32f = 'r32f' in gfx
        # r32u: R32_UINT colour attachment (vkfmt 98, device fmt 10) —
        # same raw32 single-word store of res_q[0]; the FS emits an
        # integer output (fs_r32u floatBitsToUint(vcol.r)) so the stored
        # bits equal the r32f expectation bit-for-bit — a controlled
        # A/B on FS output type + attachment format alone.
        is_r32u = 'r32u' in gfx
        # r8un/rg8un: R8_UNORM (vkfmt 9, device fmt 0, 1 B/px) and
        # R8G8_UNORM (vkfmt 16, device fmt 1, 2 B/px) colour
        # attachments — the sub-word ROP path.  Several pixels share
        # one 8 B write word; the stored value is the UNORM8 encoding
        # of the leading channels only (R for r8un, R+G for rg8un).
        # Only the blend-disabled is_bloff path is adapted; blend and
        # logicOp on sub-word attachments are refused UNSUPPORTED, so
        # every other path raises.
        is_r8un = 'r8un' in gfx
        is_rg8un = 'rg8un' in gfx
        # rgba16f: R16G16B16A16_SFLOAT colour attachment (vkfmt 97,
        # device fmt 6, 8 B/px) — the wide stage-1 path: one whole 8 B
        # beat per pixel, four fp16 channels (f32->f16 per channel, no
        # UNORM scale, inf on overflow).  Only the blend-disabled
        # is_bloff path is adapted; blend and logicOp on it are refused
        # UNSUPPORTED, so every other path raises.
        is_rgba16f = 'rgba16f' in gfx
        # rgba8u: R8G8B8A8_UINT colour attachment (vkfmt 41, device fmt
        # 15, 4 B/px) — integer channels; the FS emits uvec4
        # (fs_rgba8u floatBitsToUint(vcol)) so res_q[c] holds the f32
        # bits and f_enc8 keeps the low byte: stored byte_c =
        # f32b(_v[c])&0xFF.  Only the blend-disabled is_bloff path is
        # adapted; blend and logicOp on integer formats are refused
        # UNSUPPORTED, so every other path raises.
        is_rgba8uint = 'rgba8u' in gfx
        # vattr8u: the vertex-colour attribute is R8G8B8A8_UNORM (vkfmt
        # 37) instead of R32G32B32A32_SFLOAT — the VB packs one u8x4 word
        # per vertex and the rast gather decodes each byte *fp32(1/255)
        # into the vec4 the VS sees.  vs_pos3 forwards col verbatim so
        # all four decoded channels reach the attachment.  Only the
        # blend-disabled is_bloff path is adapted.
        # vattr8uint: the vertex-colour attribute is R8G8B8A8_UINT
        # (vkfmt 41) — same packed u8x4 VB word as vattr8u but the
        # gather copies raw bits (no UNORM normalise) and vs_uintcol
        # reads uvec4 then scales by fp32(1/255), yielding the same
        # vcol.rgb the UNORM path produces; fs_flat forces alpha=1.0 so
        # the is_bloff oracle is bit-identical — a clean A/B on the
        # integer fetch+Input-load path.  'vattr8uint' contains the
        # 'vattr8u' substring, so is_vattr8u must exclude it or both
        # flags would fire and emit vkfmt 37 instead of 41.
        is_vattr8uint = 'vattr8uint' in gfx
        # 'vattr8u1' (R8_UNORM, nc=1) also contains 'vattr8u' — exclude it
        # too or the 1-component session silently tests 4-component
        # R8G8B8B8A8_UNORM (vkfmt 37) instead of vkfmt 9.
        is_vattr8u = 'vattr8u' in gfx and not is_vattr8uint \
            and 'vattr8u1' not in gfx
        # vattr16u: the vertex-colour attribute is R16G16B16A16_UNORM
        # (vkfmt 91) — two u16 words per vertex at byte offset 8, decoded
        # per channel as fp32(u16)*fp32(1/65535) (K16=0x37800080).  The
        # stored u16 are k*257 so 65535=255*257 makes the decode land on
        # exactly k/255 and the u8 attachment re-encode to k — a clean
        # round-trip through the 16-bit normalised-fetch path.
        # vattr16uint: the vertex-colour attribute is R16G16B16A16_UINT
        # (vkfmt 95) — same two-u16-word packing as vattr16u but the
        # gather copies raw u16 (zero-extended, no UNORM normalise)
        # into a uvec4 the vs_u16ucol shader reads; vcol=vec4(col)*
        # fp32(1/65535)=*0x37800080 lands bit-identical to the UNORM16
        # decode, a clean A/B on the f_is_i16 integer-fetch path.
        # 'vattr16uint' contains 'vattr16u' so is_vattr16u must exclude
        # it or the UINT session silently emits vkfmt 91 UNORM.
        is_vattr16uint = 'vattr16uint' in gfx
        is_vattr16u = 'vattr16u' in gfx and not is_vattr16uint
        # vattr8sn: the vertex-colour attribute is R8G8B8A8_SNORM
        # (vkfmt 38) — same packed u8x4 word as vattr8u but the gather
        # sign-extends each byte and scales by fp32(1/127)
        # (K127=0x3C010204), clamping below -1.0 to -1.0.  Positive
        # bytes decode ~2x the UNORM8 value (255/127 vs 255/255 scale)
        # so the SNORM path is observable; a 0x80 byte (-128) clamps to
        # -1.0 -> u8 0 where an unsigned misread would give 255.
        is_vattr8sn = 'vattr8sn' in gfx
        # vattr16sn: the vertex-colour attribute is R16G16B16A16_SNORM
        # (vkfmt 92) — same two-u16-word packing as vattr16u but the
        # gather sign-extends each u16 and scales by fp32(1/32767)
        # (Ksn=0x38000100), clamping below -1.0.  Completes the packed
        # RGBA normalised vertex matrix (UNORM8/16 + SNORM8/16).
        is_vattr16sn = 'vattr16sn' in gfx
        # vattr16sint: the vertex-colour attribute is R16G16B16A16_SINT
        # (vkfmt 96) — same two-u16-word packing as vattr16u but the
        # gather sign-extends each u16 into an ivec4 the vs_s16col
        # shader reads; vcol=(vec4(col)+32768)*(1/65535) re-centres
        # signed [-32768,32767] onto [0,1].  'vattr16sint' collides with
        # no existing flag ('vattr16si'!='vattr16sn', no 'vattr16u').
        is_vattr16sint = 'vattr16sint' in gfx
        # vattr32uint: the vertex-colour attribute is R32G32B32A32_UINT
        # (vkfmt 107) — four u32 components at byte offset 8 (one word
        # each, no packing).  The gather copies raw u32 (zero-extended)
        # into a uvec4 the vs_u32col shader reads; vcol=vec4(col)*2^-32.
        # Stored u32 = k*2^24 keeps the value exact in f32 (k in the top
        # byte) so vec4(col)*2^-32 lands on exactly k/256 — a clean,
        # bit-exact oracle on the f_is_int 32-bit fetch path.  The k*2^24
        # pattern puts the significant bits in [31:24] so a 16-bit
        # truncation would read 0 and be caught.
        # 'vattr32uint' collides with no existing flag.
        is_vattr32uint = 'vattr32uint' in gfx
        # vattr32sint: the vertex-colour attribute is R32G32B32A32_SINT
        # (vkfmt 108) — same four-u32-word VB packing as vattr32uint but
        # the bits are read as signed s32 into an ivec4 the vs_s32col
        # shader reads; vcol=(vec4(col)+2^31)*2^-32 re-centres signed
        # [-2^31,2^31-1] onto [0,1].  The stored k*2^24 bit patterns give
        # a real mix of negative/positive s32 -> genuine sign coverage.
        # 'vattr32sint' collides with no existing flag.
        is_vattr32sint = 'vattr32sint' in gfx
        # vattr16f: the vertex-colour attribute is R16G16B16A16_SFLOAT
        # (vkfmt 97) — same two-u16-word packing but each u16 is an IEEE
        # binary16 pattern decoded by f_f16_f32 (subnormals flush to
        # signed zero).  Exercises the fp16->fp32 vertex-fetch path,
        # distinct from the integer normalised formats.
        is_vattr16f = 'vattr16f' in gfx
        # vattrrgb8u: the vertex-colour attribute is R8G8B8_UNORM
        # (vkfmt 23) — three u8 components packed into one word at
        # offset 8; the gather's missing-component fill supplies alpha
        # = 1.0f, exercising the nc=3 decode loop bound and the
        # (0,0,0,1) vertex-attribute default.
        is_vattrrgb8u = 'vattrrgb8u' in gfx
        # vattrrg8u / vattr8u1: two- and one-component R8*_UNORM colour
        # attributes (vkfmt 16 / 9) — the u8n_q loop bound drops to 2
        # and 1, filling G/B (and alpha) from the (0,0,0,1) default.
        is_vattrrg8u = 'vattrrg8u' in gfx
        is_vattr8u1 = 'vattr8u1' in gfx
        # vattr8sint: the vertex-colour attribute is R8G8B8A8_SINT
        # (vkfmt 42) — same packed u8x4 VB word as vattr8u/uint but the
        # gather sign-extends each s8 (no normalise) into an ivec4 the
        # vs_sintcol shader reads; vcol=(vec4(col)+128)*(1/255) re-centres
        # signed [-128,127] onto [0,1].  'vattr8sint' collides with no
        # existing flag ('vattr8s'!='vattr8u', 'vattr8si'!='vattr8sn').
        is_vattr8sint = 'vattr8sint' in gfx
        # colourWriteMask stays logical-channel (R=1,G=2,B=4,A=8): cwmr
        # keeps R only, cwmb keeps B only — paired with is_bgra these
        # expose a mask applied in byte order instead of channel order.
        cwm_mask = (0x1 if 'cwmr' in gfx else 0x4 if 'cwmb' in gfx
                    else 0x7 if is_cwm else 0xF)
        if is_cwm or is_bloff:
            is_bop = True
            if bop_op is None:
                bop_op = 0
        if is_srgb and not (is_bop or is_lop):
            raise ValueError('srgb attachment only adapted on the is_bop/'
                             'is_lop paths')
        if is_r32f and not is_bloff:
            raise ValueError('r32f attachment only adapted on the is_bloff '
                             'path')
        if is_r32u and not is_bloff:
            raise ValueError('r32u attachment only adapted on the is_bloff '
                             'path')
        if (is_r8un or is_rg8un) and not is_bloff:
            raise ValueError('sub-word attachment only adapted on the '
                             'is_bloff path')
        if is_rgba16f and not is_bloff:
            raise ValueError('rgba16f attachment only adapted on the '
                             'is_bloff path')
        if is_rgba8uint and not is_bloff:
            raise ValueError('rgba8u attachment only adapted on the '
                             'is_bloff path')
        if is_vattr8u and not is_bloff:
            raise ValueError('vattr8u vertex attribute only adapted on '
                             'the is_bloff path')
        if is_vattr8uint and not is_bloff:
            raise ValueError('vattr8uint vertex attribute only adapted '
                             'on the is_bloff path')
        if is_vattr8sint and not is_bloff:
            raise ValueError('vattr8sint vertex attribute only adapted '
                             'on the is_bloff path')
        if is_vattr16u and not is_bloff:
            raise ValueError('vattr16u vertex attribute only adapted on '
                             'the is_bloff path')
        if is_vattr16uint and not is_bloff:
            raise ValueError('vattr16uint vertex attribute only adapted '
                             'on the is_bloff path')
        if is_vattr16sint and not is_bloff:
            raise ValueError('vattr16sint vertex attribute only adapted '
                             'on the is_bloff path')
        if is_vattr32uint and not is_bloff:
            raise ValueError('vattr32uint vertex attribute only adapted '
                             'on the is_bloff path')
        if is_vattr32sint and not is_bloff:
            raise ValueError('vattr32sint vertex attribute only adapted '
                             'on the is_bloff path')
        if is_vattr8sn and not is_bloff:
            raise ValueError('vattr8sn vertex attribute only adapted on '
                             'the is_bloff path')
        if is_vattr16sn and not is_bloff:
            raise ValueError('vattr16sn vertex attribute only adapted on '
                             'the is_bloff path')
        if is_vattr16f and not is_bloff:
            raise ValueError('vattr16f vertex attribute only adapted on '
                             'the is_bloff path')
        if is_vattrrgb8u and not is_bloff:
            raise ValueError('vattrrgb8u vertex attribute only adapted on '
                             'the is_bloff path')
        if is_vattrrg8u and not is_bloff:
            raise ValueError('vattrrg8u vertex attribute only adapted on '
                             'the is_bloff path')
        if is_vattr8u1 and not is_bloff:
            raise ValueError('vattr8u1 vertex attribute only adapted on '
                             'the is_bloff path')
        if is_a2o and not is_bloff:
            raise ValueError('alphaToOne only adapted on the is_bloff '
                             'path (blend-off keeps _v post-blend)')
        # _enc8: store encode for one f32 channel on attachment 0 — on an
        # sRGB attachment RGB goes linear-u12 -> sRGB8 while alpha (and
        # every channel on a non-sRGB attachment) stays UNORM8.  Mirrors
        # f_enc8; used for the clear word, the blend dst bytes and the
        # covered blend result alike.
        def _enc8(c, v):
            # rgba8u: integer channels — f_enc8 keeps the low byte of the
            # 32-bit value; on this path v is the f32 pattern (clear
            # uint32=f32b(clear) or the interpolated channel's f32b), so
            # the stored byte is the f32 mantissa-low byte.
            if is_rgba8uint:
                return f32b(v) & 0xFF
            if is_srgb and c < 3:
                return srgb_lut.lin12_to_srgb8(cl_f32_u12(f32b(v)))
            return cl_f32_u8(f32b(v))
        is_wide = 'vbwide' in gfx
        # kill: fs_kill discards on a FragCoord 8x8 checkerboard — the
        # helper-lane path; vs_pos3 keeps vcol constant so tri_w holds
        # killfn: fs_kill_fn is the divergent function-call variant —
        # odd-x lanes die inside killer(), even-x survive via other()
        # (vcol*2) then +0.25 blue; checked before is_kill since
        # 'killfn' also contains 'kill'
        is_killfn = 'killfn' in gfx
        is_kill = 'kill' in gfx and not is_killfn
        # fncall: fs_fncall — non-divergent depth-3 call chain (l2->l3->
        # shade) + inout param (dark) + early return (early); constant
        # vcol -> deterministic colour, no discard
        is_fncall = 'fncall' in gfx
        # grad: per-vertex DISTINCT colours -> smooth-varying
        # interpolation oracle; bit-exact fpnew replication (16.8 edges
        # -> I2F -> *rcpa -> *vrw -> ADD-sum -> DIV-rs, then per-comp
        # MUL/FMADD/FMADD/MUL -> f_f32_u8).  Colour-only, no depth.
        is_grad = 'grad' in gfx
        # fcolor: same gradient vertex data but fs_color adds the
        # per-fragment FS expression vcol*0.5 + FragCoord.x*0.001 —
        # exercises interpolated varyings AND per-pixel FS arithmetic
        is_fcolor = 'fcolor' in gfx
        # gpush: fragment reads a push_constant block — fs_push emits
        # o.rgb = vcol.rgb + pc.rgb.  Exercises the vkCmdPushConstants ->
        # bindings._push -> operation.push -> pshade -> spirv_model
        # PushConstant-load path end-to-end through the graphics
        # pipeline (the only leg with no prior non-zero bench).  'gpush'
        # collides with no existing flag substring.
        is_gpush = 'gpush' in gfx
        # gpushpc2: same push-constant bench but the block is staged via
        # vkCmdPushConstants2 — the VkPushConstantsInfo struct flattens
        # to the identical record shape, exercising the *2 decode path.
        is_pc2 = 'pc2' in gfx
        # trivb2: standard triangle but the vertex buffer binds through
        # vkCmdBindVertexBuffers2 — appends per-binding size+stride
        # operands after the offsets (static-stride fetch unchanged).
        is_vb2 = 'vb2' in gfx
        # mrt: TWO colour attachments (G3a-iv-n).  fs_mrt emits
        # location0->ca[0] (o0 = the fs_color gradient, att0 reuses the
        # is_fcolor oracle) and location1->ca[1] (o1 = R/B swap of o0 —
        # a pure channel permutation so the per-channel UNORM8 encode
        # commutes and att1's word is a byte-permute of att0's).  Reuses
        # the is_gradlike pos+col vertex layout (vs_pos3/vcol, GRAD_COLS)
        # so att0's coverage/interp is bit-identical to is_fcolor.
        is_mrt = 'mrt' in gfx and not is_fcolor
        # mrtb: MRT + per-attachment BLEND on attachment 1 only — the
        # first dr_q.blend[at_q] per-attachment independence coverage
        # (is_mrt uses pColorBlendState=None -> blend off both att).
        # Token 'mrtb' keeps is_mrt ('mrt' substring) while 'blend' is
        # NOT a substring -> is_blend stays False (no FS/oracle clash).
        # att0 blendEnable=0 (raw o0), att1 blendEnable=1 SRC_ALPHA/
        # ONE_MINUS_SRC_ALPHA colour + alpha (is_blend's factor set).
        is_mrtblend = 'mrtb' in gfx
        # mrt3/mrt4: THREE/FOUR colour attachments — 'mrt3'/'mrt4' keep
        # is_mrt ('mrt' substring) so att0+att1 plumbing runs unchanged;
        # is_mrt3 adds att2 (img3/view3/imem3/rb4, FS-out loc2 -> ca[2],
        # clearv_q[8..11]), is_mrt4 adds att3 (img4/view4/imem4/rb5, loc3
        # -> ca[3], clearv_q[12..15]) and exercises at_q=3, the LAST
        # cursor value (S_ROP_NX terminates the fragment after att3).
        # is_mrt4 implies is_mrt3 so the att2 plumbing runs for both;
        # n_col generalises the 1/2/3/4-attachment count.
        # is_mrt8: EIGHT colour attachments — the widened ca[7:0]/
        # ca_valid[7:0]/blend[7:0] + at_q[2:0] path.  mrt8 implies the
        # is_mrt4->is_mrt3->is_mrt chain so attachments 0..3 reuse the
        # proven plumbing; attachments 4..7 (img5..8/view5..8/imem5..8/
        # rb6..9) are wired by the is_mrt8-guarded blocks below.
        is_mrt8 = 'mrt8' in gfx
        is_mrt4 = ('mrt4' in gfx) or is_mrt8
        is_mrt3 = ('mrt3' in gfx) or is_mrt4
        n_col = 8 if is_mrt8 else (4 if is_mrt4 else
               (3 if is_mrt3 else (2 if is_mrt else 1)))
        # mrtlop: MRT + logicOp (VkLogicOp XOR) on EVERY colour attachment.
        # 'mrt{,3,4}lop' keeps is_mrt/is_mrt3/is_mrt4 (2/3/4 att) but each
        # contains NO lop_* token so is_lop/lop_op stay unset — logicOp is
        # enabled explicitly below with a fixed XOR.  logicOp is pipeline-
        # GLOBAL (logic_op_en) but the ROP reads dr_q.ca[at_q] dst PER-
        # ATTACHMENT, so each att's permuted src is XORed against its OWN
        # clear — proving per-attachment dst reads across at_q=0..n_col-1.
        is_mrtlop = is_mrt and ('lop' in gfx) and (lop_op is None)
        is_gradlike = is_grad or is_fcolor or is_mrt
        # deriv: fs_deriv exercises the quad-lane derivative chain
        # (OpDPdx/DPdy/Fwidth coarse + DPdxFine/DPdyCoarse/FwidthFine)
        # on the smooth vcol varying — needs a FULLSCREEN triangle so
        # every 2x2 quad is complete (no helper-lane ambiguity) and the
        # affine (w=1) slopes are exact constants.
        is_deriv = 'gpos_deriv_1' in gfx
        is_gradlike = is_gradlike or is_deriv
        # deriv2: fs_deriv2 takes TWO varyings (vuv vec2 @loc0 from the
        # uv attribute, vc vec4 @loc1 from c) via vs_uvc — three vertex
        # attributes {pos@0,uv@8,c@16} stride 32 — and uses only the
        # COARSE derivative ops (fwidth, dFdx).  Same fullscreen-tri
        # complete-quad requirement as is_deriv; handled by its own
        # vertex/oracle branches (not is_gradlike's 2-attr layout).
        is_deriv2 = 'gpos_deriv2_1' in gfx
        # demdrv: fs_demote_deriv demotes odd-x lanes to helpers (they
        # still feed quad derivatives) then computes v=fragx*0.5+
        # fragy*0.25+vcol.b through a Function-storage local and emits
        # (dFdxFine(v), v, vcol.g, 1).  Reuses the fullscreen
        # pos+col layout (is_gradlike) with vs_pos3/vcol.
        is_demdrv = 'gpos_demdrv_1' in gfx
        is_gradlike = is_gradlike or is_demdrv
        # persp: vs_clip emits gl_Position=(pos.x,pos.y,0.5*pos.z+0.5,
        # -pos.z) so clip w=-pos.z VARIES per vertex -> real
        # perspective-correct varying interpolation (vrw=1/w, pv=lam*
        # rcpa*vrw, rs=1/sum).  vec3-pos stride-32 layout like is_dpair;
        # gfx_grad_pixels already models the w path bit-exactly.  Own
        # vertex/oracle branches (not is_gradlike's vec2-pos layout).
        is_persp = 'gpos_persp_1' in gfx
        # depthClamp: vs_clip pos.z=-0.2 -> clip (x,y,0.4,0.2), ndc z=2.0
        # beyond far.  depthClampEnable=1 (dclamp) skips near/far clip so
        # the triangle rasterizes; =0 (dclampoff) clips it -> empty fb.
        is_dclampoff = 'gpos_dclampoff' in gfx
        is_dclamplike = is_dclampoff or 'gpos_dclamp' in gfx
        is_dclamp = is_dclamplike and not is_dclampoff
        # depth: D32_SFLOAT depth attachment + depthWriteEnable — the
        # vec2 pos format leaves vs_pos3's pos.z=0 so gl_Position.z=0 is
        # a constant depth; write-only (depthTestEnable=0) validates the
        # attachment/readback path before any compare is added
        # dtest: depth attachment + depthTestEnable=1 (LESS) over a
        # vec3-pos attribute — two overlapping triangles at different
        # vertex z give real Z-compare coverage.  is_dpair covers the
        # compare-op family: LESS draws near(z=0.25,red) first then far
        # (z=0.75,blue); GREATER draws far first so the larger depth is
        # committed before the near tri tests it.  Each *_off twin is the
        # test-disabled control proving both tris rasterize.
        # Per-session compare parameters: (op, clear, z_near, z_far,
        # far_first, red_wins).  z_near/z_far are the red/blue vertex
        # depths; far_first draws the far(blue) tri before near(red);
        # red_wins picks the covered-pixel colour/depth oracle.  Each
        # *_off twin shares its on-twin's geometry and differs only in
        # depthTestEnable + which tri wins (last-drawn overwrites).
        # LESS/GREATER are the strict inequalities; EQUAL/NOTEQUAL the
        # strict equalities; LEQUAL/GEQUAL put a frag AT the clear depth
        # (the inclusive boundary the strict ops reject); ALWAYS/NEVER
        # exercise the two decode extremes.  op is the VkCompareOp code.
        _DPQ = {
            'dneveroff': (0, 1.0, 0.25, 0.75, False, False),
            'dalwoff':   (7, 1.0, 0.25, 0.75, False, False),
            'dleqoff':   (3, 0.5, 0.5,  0.75, False, False),
            'dgeqoff':   (6, 0.5, 0.25, 0.5,  True,  True),
            'dgtoff':    (0, 0.0, 0.25, 0.75, True,  True),
            'dgreat':    (4, 0.0, 0.25, 0.75, True,  False),
            'deqoff':    (2, 0.5, 0.5,  0.75, False, False),
            'dneoff':    (5, 0.5, 0.5,  0.5,  False, False),
            'dnever':    (0, 1.0, 0.25, 0.75, False, False),
            'dtest':     (1, 1.0, 0.25, 0.75, False, True),
            'dtoff':     (0, 1.0, 0.25, 0.75, False, False),
            'dgeq':      (6, 0.5, 0.25, 0.5,  True,  False),
            'dleq':      (3, 0.5, 0.5,  0.75, False, True),
            'dalw':      (7, 1.0, 0.25, 0.75, False, False),
            'deq':       (2, 0.5, 0.5,  0.75, False, True),
            'dne':       (5, 0.5, 0.5,  0.5,  False, False),
            # d16lt: D16_UNORM depth-compare pair — LESS, clear 1.0, near
            # (red, z 0.25) drawn first then far (blue, z 0.4); red wins.
            # far z 0.4 is the discriminator: a stored 0.25 decoded ~2x too
            # large reads ~0.502, and 0.4 < 0.502 would let far win.
            'd16lt':     (1, 1.0, 0.25, 0.4,  False, True),
        }
        # longest token wins so '*off' controls beat their on-prefixes
        # ('deq' is a prefix of 'deqoff', 'dnever' of 'dneveroff', and
        # 'dne' would otherwise match every 'dnever*' session).
        _dp_key = max((k for k in _DPQ if k in gfx), key=len, default=None)
        # depthBounds pair: same two-tri vec3-pos geometry as dpair but
        # depthTestEnable=0 + depthBoundsTestEnable=1 — the [min,max]
        # window (not a compare op) decides which tri survives.  dbnd
        # bounds=[0,0.5] keeps near(z=0.25,red) and discards far
        # (z=0.75,blue) -> red; dbndoff disables the test -> far(last)
        # wins blue.  'dbnd' is a prefix of 'dbndoff' -> guard.
        is_dbndoff = 'dbndoff' in gfx
        is_dbnd    = 'dbnd' in gfx and not is_dbndoff
        # dbias: constant-depth tris -> slope term skipped (slopeFactor
        # =0) -> bias = constantFactor*r = 0.25*1.0f = 0.25f added to z.
        # dtest-like LESS pair so the biased depth readback (z+0.25)
        # proves the bias reached the depth buffer.
        is_dbias   = 'dbias' in gfx
        # dw0: depthWriteEnable=0 over the dtest LESS pair — the depth
        # test still gates fragments (both tris pass vs the 1.0 clear
        # since the buffer is never written) but no depth is committed,
        # so the last-drawn far(blue) tri wins colour and the depth
        # attachment keeps dp_clear everywhere.
        is_dw0     = 'dw0' in gfx
        is_dpair   = ((_dp_key is not None) or is_dbnd or is_dbndoff
                      or is_dbias or is_dw0)
        is_depth   = is_dpair or 'depth' in gfx
        # stencil: a D24S8 depth-stencil attachment with stencilTestEnable
        # + front/back VkStencilOpState.  The raster runs the S_DZ_RD->C2
        # path (depth_test must be 1) and writes the packed
        # {stencil[31:24], depth_unorm24[23:0]} word.  is_ds marks "a
        # depth-or-depth-stencil attachment is present" for the shared
        # attachment plumbing (dimg/dview/renderpass/framebuffer/copy).
        is_stencil = 'stencil' in gfx
        # d16: D16_UNORM depth attachment (vkfmt 124, 2 B/px) on a
        # depth-compare pair — the readback packs two u16 per word.
        is_d16    = 'd16' in gfx
        # stencil_df: depthFailOp variant — depthCompareOp=NEVER makes every
        # covered fragment fail depth while stencil compareOp=ALWAYS passes,
        # so the S_DZ_C2 depthFail branch (not the pass branch) fires.
        is_stdf   = 'stencil_df' in gfx
        # stencil_f: failOp variant — stencil compareOp=EQUAL(ref 0xC3) vs
        # the cleared stencil 0 fails, so the S_DZ_C2 stencil-fail branch
        # fires failOp=REPLACE before depth is even evaluated.
        is_stf    = 'stencil_f' in gfx
        # stencil_inv: passOp=INVERT arithmetic variant — ~oldb on the
        # cleared stencil 0 -> 0xFF, proving f_sop's non-REPLACE op path
        # under the normal depth-ALWAYS pass branch.
        is_stinv  = 'stencil_inv' in gfx
        # stencil_clr: NONZERO stencil clear — the depth attachment's
        # VkClearValue colour uint32[1] slot carries the stencil byte
        # (0x33) which cmdexec loads into clear_color[1] and the D24S8
        # CLEAR packs as {stencil,depth}.  compareOp=EQUAL ref=0x33 then
        # proves the cleared value landed; passOp=INCR_SAT turns 0x33->0x34.
        is_stclr  = 'stencil_clr' in gfx
        # stencil_msk: writeMask variant — passOp=REPLACE ref=0xFF under
        # writeMask=0xF0 (compareMask stays 0xFF) so f_sop's
        # (oldb & ~mask)|(n & mask) writes only the high nibble: cleared 0
        # -> 0xF0, proving the writeMask gating (0xFF mask would give 0xFF).
        is_stmsk  = 'stencil_msk' in gfx
        # stencil op fields for pDepthStencilState — every one reduces to
        # the original zeros / compareOp=ALWAYS / reference=0 when no
        # stencil variant is active (byte-identical for existing sessions).
        _stf_fail  = 1 if is_stclr else (2 if is_stf else 0)          # ZERO/REPLACE
        _stf_pass  = (3 if is_stclr else                                # INCR_SAT
                      (5 if is_stinv else                               # INVERT
                       (2 if (is_stencil and not is_stdf and not is_stf
                              and not is_stinv and not is_stclr)
                        else 0)))                                      # REPLACE/KEEP
        _stf_dfail = 2 if is_stdf else 0                               # REPLACE/KEEP
        _stf_cmp   = 2 if (is_stf or is_stclr) else 7                  # EQUAL/ALWAYS
        _stf_ref   = (0x33 if is_stclr else
                      (0xC3 if is_stf else
                       (0xA5 if is_stdf else
                        (0xFF if is_stmsk else
                         (0x5A if is_stencil else 0)))))
        # compareMask/writeMask are independent VkStencilOpState fields;
        # only is_stmsk narrows writeMask (compareMask stays full-byte).
        _stf_cmask = 0xFF if is_stencil else 0
        _stf_wmask = (0xF0 if is_stmsk else _stf_cmask)
        is_ds      = is_depth or is_stencil
        # secnd: GRAPHICS secondary command buffer — the draw-state
        # records (BindPipeline/binds/Viewport/Scissor/Draw) are recorded
        # into cb2 (level=SECONDARY, inheritanceInfo={renderPass,
        # subpass=0, framebuffer}) and the primary runs BeginRenderPass
        # -> vkCmdExecuteCommands([cb2]) -> EndRenderPass.  Exercises the
        # cmdexec one-deep secondary stack on CLS_WORK draw records with
        # the primary's active render-pass attachments (ca_q/da_q).
        is_secnd   = 'secnd' in gfx
        # msub: MULTI-SUBPASS render pass — subpassCount=2 with two
        # identical colour-only VkSubpassDescription (both ref attachment
        # 0).  The graphics pipeline is created for subpass=1 and the
        # primary runs BeginRenderPass -> vkCmdNextSubpass (advances the
        # active subpass 0->1, re-snapshotting ca_q/da_q from the
        # sp_cref_q/sp_dref_q row) -> draw-state -> Draw -> EndRenderPass.
        # Exercises cmdexec's bounded multi-subpass table + NextSubpass
        # re-snapshot + pipeline-subpass admission (sp_act==pipeline
        # aux[9:8]) for a draw in subpass>0.  Single pipeline: all draws
        # land in subpass 1 (subpass-0 draws are already covered by every
        # other session).
        is_ms      = 'msub' in gfx and not is_ds and not is_mrt \
            and not is_secnd
        is_dne     = _dp_key == 'dne'       # NOTEQUAL-on rejects all
        is_dnever  = _dp_key == 'dnever'    # NEVER-on rejects all
        if _dp_key is not None:
            (dp_op, dp_clear, dp_z_near, dp_z_far,
             dp_far_first, dp_red_wins) = _DPQ[_dp_key]
            dp_test_on = not _dp_key.endswith('off')
        elif is_dbias:
            (dp_op, dp_clear, dp_z_near, dp_z_far,
             dp_far_first, dp_red_wins) = (1, 1.0, 0.25, 0.75, False,
                                           True)
            dp_test_on = True
        elif is_dbnd or is_dbndoff:
            (dp_op, dp_clear, dp_z_near, dp_z_far,
             dp_far_first, dp_red_wins) = (0, 1.0, 0.25, 0.75, False,
                                           is_dbnd)
            dp_test_on = False
        elif is_dw0:
            # LESS-on, near-first: depth write off -> far(blue) wins the
            # colour (last drawn, no depth rejection) -> red_wins=False.
            (dp_op, dp_clear, dp_z_near, dp_z_far,
             dp_far_first, dp_red_wins) = (1, 1.0, 0.25, 0.75, False,
                                           False)
            dp_test_on = True
        else:
            (dp_op, dp_clear, dp_z_near, dp_z_far,
             dp_far_first, dp_red_wins, dp_test_on) = (0,) * 7
        # G3b-iii F8: drawind/drawindx issue the same triangle through
        # DrawIndirect/DrawIndexedIndirect — the operand sits at a
        # 4-mod-8 byte offset inside a dedicated INDIRECT buffer to
        # exercise the unaligned fetch word selection
        is_drawindx = 'drawindx' in gfx
        # drawindxmesh: same 3-vert indexed triangle as drawindx but the
        # u16 index list is {0,1,2} repeated to fill ib2 (indexCount=240,
        # ~4 vertex batches) — exercises post-transform vertex reuse
        # across batches through the real shader path
        is_dixmesh = 'drawindxmesh' in gfx
        # drawindxmd<N>: indexed multi-draw-indirect — N stride-stepped
        # 20-byte VkDrawIndexedIndirectCommand structs; the u16 index
        # list relocates to ib2+0x100 so it clears the command block.
        is_ixmd = 'drawindxmd' in gfx
        # drawindxcnt: vkCmdDrawIndexedIndirectCount — the indexed Count
        # variant; stride-stepped commands + count u32 (ib2+0x180) +
        # relocated index list (ib2+0x100) all share ib2.
        is_ixcnt = 'drawindxcnt' in gfx
        # drawindxib2: same indexed-indirect triangle but the index
        # buffer binds through vkCmdBindIndexBuffer2 — the *2 operand
        # adds a byte-size bound (ib2+0x20 index list) alongside offset.
        is_ib2 = 'ib2' in gfx
        # drawindxu8: same indexed-indirect triangle but the index list
        # binds as VK_INDEX_TYPE_UINT8 (1000265000, Vulkan 1.4
        # indexTypeUint8) — the {0,1,2} bytes decode to the identical
        # triangle as the u16 list, so the readback matches drawindx.
        is_u8idx = is_drawindx and 'u8' in gfx
        is_drawind = 'drawind' in gfx and not is_drawindx
        # drawindmd<N>: multi-draw-indirect — N stride-stepped identical
        # VkDrawIndirectCommand structs issue N work items over the one
        # shared triangle footprint (identical draws union to a single
        # coverage).
        _mdraw = 1
        if is_drawind and 'drawindmd' in gfx:
            _s = gfx.split('drawindmd', 1)[1]
            _n = ''
            for _c in _s:
                if _c.isdigit():
                    _n += _c
                else:
                    break
            _mdraw = int(_n) if _n else 1
        _imdraw = 1
        if is_ixmd:
            _s = gfx.split('drawindxmd', 1)[1]
            _n = ''
            for _c in _s:
                if _c.isdigit():
                    _n += _c
                else:
                    break
            _imdraw = int(_n) if _n else 1
        # dindcnt: vkCmdDrawIndirectCount — the draw count is a u32 in
        # countBuffer (ib2 at buffer offset 0x100) clamped to maxDrawCount,
        # NOT a record operand.  _cdraw stride-stepped 16B command structs
        # fill ib2; the stored count selects how many actually issue.
        is_dcnt = 'dindcnt' in gfx
        _cdraw, _cmax, _ccount = 4, 4, 2
        # dindcntz: stored count=0 -> the executor issues no draw work and
        # allocates no raster scratch; dindcntx: stored count=9 > maxDrawCount
        # -> clamped to 4 draws.  Both exercise the count-buffer clamp the
        # cmdexec unit bench covers, end-to-end through the tape.
        if 'dindcntz' in gfx:
            _ccount = 0
        elif 'dindcntx' in gfx:
            _ccount = 9
        # statvp: pipeline carries a static pViewportState and the
        # command buffer emits NO SetViewport/SetScissor — coverage must
        # come from the ObjPay-baked viewport/scissor (the CTS
        # makeGraphicsPipeline shape: populated viewports vector, no
        # VK_DYNAMIC_STATE_* entries)
        is_statvp = 'statvp' in gfx
        # withcnt: emit vkCmdSet{Viewport,Scissor}WithCount(count=1)
        # instead of the base commands — identical VP/SC values so the
        # coverage oracle is unchanged; exercises the *2 payload path
        is_wc = 'withcnt' in gfx
        # ptsrg8: dEQP-VK.memory.pipeline_barrier.*_vertex_buffer_stride_2
        # shape — RG8_UNORM position at stride 2, POINT_LIST, the CTS
        # shaders verbatim (gl_PointSize = 1, no varyings, constant-white
        # FS with no inputs)
        # ptsvidx: the index/storage/uniform-buffer render shape — NO
        # vertex input state entries (0 bindings, 0 attributes); the VS
        # derives the point from gl_VertexIndex
        is_vidx = 'ptsvidx' in gfx
        is_pts = 'ptsrg8' in gfx or is_vidx
        # lgpt: Vulkan 1.4 largePoints — the ptsrg8 point pipeline with
        # gl_PointSize = 4 (vs_cts_lgpt.spv) so each vertex covers an
        # s x s fragment square instead of one pixel.  The name carries
        # 'ptsrg8' so is_pts still selects the point topology/FS; 'lgpt'
        # only overrides the VS and the coverage footprint.
        is_lgpt = 'lgpt' in gfx
        # pcoord: largePoints gl_PointCoord — the lgpt point pipeline with
        # an FS that reads the builtin (fs_pcoord.spv -> BuiltIn PointCoord
        # -> FS-in record +168).  'pcoord' is unique; is_pts/is_lgpt still
        # select the POINT_LIST topology, RG8 vertex buffer and the
        # PointSize=4 VS, so the name carries 'ptsrg8'+'lgpt' too.
        is_pcoord = 'pcoord' in gfx
        # inst: instanced draw — vs_inst offsets clip-x by
        # 0.4*gl_InstanceIndex-0.6 per instance; fs_flat keeps one
        # colour so expected coverage is the union over INST_N
        # instances (vertex-rate pos/col attributes are reused; only
        # the gl_InstanceIndex builtin differs per instance)
        is_inst = 'inst' in gfx
        INST_N = 4
        # vtex/ftex: stage texture — vs_texlod samples a 1x1 uniform
        # COMBINED_IMAGE_SAMPLER at set0/binding0 (stageFlags VERTEX)
        # and emits the constant texel colour as vcol; ftex instead lets
        # vs_tex pass uv through and fs_tex_implicit sample it in the
        # FRAGMENT stage (implicit LOD).  Both keep constant colour so
        # tri_w holds — the sampler2d_fixed_vertex / fragment shapes.
        is_vtex = 'vtex' in gfx
        is_ftex = 'ftex' in gfx
        # ftexb: fragment textureBias — same 1x1 CIS but the FS applies
        # an explicit LOD bias (vcol.z==0 -> bias 0), a distinct
        # OpImageSample* bias path from fs_tex_implicit's plain LOD
        is_ftexb = 'ftexb' in gfx
        # ftexa: fragment sampler2DArray — a 2-layer arrayed image +
        # 2D_ARRAY view; vcol.z==0 selects layer 0 so the uniform
        # texel keeps tri_w while exercising the arrayed fetch path
        is_ftexa = 'ftexa' in gfx
        # ftexg: fragment textureGather — fs_tex_gather runs OpImageGather
        # (comp0->R, comp1->G) plus textureGatherOffset on the same 1x1
        # CIS; every footprint corner clamps to the one texel so the
        # output is a fixed function of tri_w, not tri_w itself
        is_ftexg = 'ftexg' in gfx
        # ftexn: fragment NEAREST multi-texel — first real W_TX* sample:
        # a 4x4 RGBA8 image + per-vertex uv spanning [0,1] so the smooth
        # vcol.xy varying selects different texels per covered pixel;
        # oracle interpolates uv bit-exact (gfx_grad_pixels) then applies
        # the NEAREST coord transform floor(u*w)/floor(v*h)+CLAMP_TO_EDGE
        # and the RGBA8 UNORM decode (byte*0x101 -> f32 -> u8 identity).
        is_ftexn = 'ftexn' in gfx
        # ftexl: fragment LINEAR multi-texel — same 4x4 CIS + uv field but
        # the sampler runs bilinear: 8.8 coords floor(u*w*256-128) pick a
        # texel + 8-bit fraction, four CLAMP-wrapped corners weighted
        # wu*wv (sum 65536) accumulate gw*ch (ch=byte*0x101 u16) then
        # rr=(acc+0x8000)>>16 -> wb=rr*K(0x37800080) -> UNORM8.
        is_ftexl = 'ftexl' in gfx
        # ftexr: NEAREST multi-texel with REPEAT wrap — same 4x4 CIS but
        # uv spans beyond [0,1] so floor(u*w) lands outside [0,w) and the
        # integer coord wraps mod w (f_twrap REPEAT arm, m=0).
        is_ftexr = 'ftexr' in gfx
        # ftexmir: NEAREST multi-texel + MIRRORED_REPEAT wrap — same 4x4
        # CIS + wide uv as ftexr but addressMode=1 exercises the f_twrap
        # m=1 mirror-fold arm (mm=i|-i-1, r=mm%(2n), reflect r>=n).
        is_ftexmir = 'ftexmir' in gfx
        # ftexc: NEAREST multi-texel + CLAMP_TO_BORDER — same 4x4 CIS +
        # wide uv; coords outside [0,dim) raise the f_twrap m=3 border
        # flag -> f_bord16 border colour instead of a texel fetch.
        # borderColor=5 (INT_OPAQUE_WHITE) -> all-0xFFFF = opaque white.
        is_ftexc = 'ftexc' in gfx
        # ftexs: NEAREST + RGBA8_SRGB + CLAMP_TO_EDGE — exercises the W_TXD
        # sRGB decode LUT (RGB only; alpha stays UNORM) -> u16 linear ->
        # *1/65535 fp32 -> UNORM8 store.
        is_ftexs = 'ftexs' in gfx
        # ftexls: LINEAR + RGBA8_SRGB — the common real-world sRGB config;
        # each bilinear corner decodes sRGB->linear (RGB) before the
        # wu*wv weight accumulate, alpha stays UNORM.  'ftexls' contains
        # 'ftexl' (LINEAR) but NOT 'ftexs', so is_ftexl drives the branch.
        is_ftexls = 'ftexls' in gfx
        # ftex_gath: OpImageGather (96) component 0 + OpImageGather with
        # ConstOffset (1,0) component 1 — the four footprint texels in
        # (i0,j1),(i1,j1),(i1,j0),(i0,j0) order, unfiltered, CLAMP_TO_EDGE.
        # The underscore keeps 'ftexg' (single-texel gather) from matching.
        is_ftexgath = 'ftex_gath' in gfx
        # ftexh: fragment NEAREST + RGBA16F (R16G16B16A16_SFLOAT, device
        # id 6 / vkfmt 97 / BPP8) — first non-UNORM8 sampled format; each
        # texel is 4x fp16 = 8B (2 u32 words), decode fp16->fp32->UNORM8.
        is_ftexh = 'ftexh' in gfx
        # ftex_lod: fragment explicit-LOD trilinear — textureLod lod=1.5
        # -> le=24 q4.4 -> m0=1,m1=2,fw=128 (0.5 blend) over a 3-mip
        # 4x4->2x2->1x1 RGBA8 image.  Exercises the W_TX* mip walk +
        # per-mip bilinear + u16 trilinear blend WITHOUT quad derivatives
        # (the underscore keeps 'ftexl' LINEAR from matching).
        is_ftexlod = 'ftex_lod' in gfx
        # ftexi: fragment IMPLICIT-LOD mip/trilinear — fs_mip runs
        # texture() -> OpImageSampleImplicitLod.  uv=(FragCoord.x^2/128,
        # vcol.y): quad finite-difference derivatives -> rho2 -> SFU
        # log2 -> lambda -> per-pixel le -> m0/m1/fw -> trilinear over
        # the same 3-mip image.  REPEAT wrap (uv.x spans ~[0,32]).
        is_ftexi = 'ftexi' in gfx
        # ftex_bias: fragment IMPLICIT-LOD + Bias image operand —
        # fs_tex_bias runs texture(tex,vcol.xy,vcol.z) ->
        # OpImageSampleImplicitLod(87) Bias %vcol.z.  coord=vcol.xy
        # (pure smooth interp like ftexq) and the bias=vcol.z sweeps
        # ~[-1.5,+1.5] via vs_texbias so lambda+bias crosses the
        # mip0/mip1/mip2 select boundaries -> real per-pixel mip
        # variation driven by the Bias operand.  Shares the is_ftexi
        # 3-mip LINEAR trilinear plumbing; only coord source, the
        # lod_in=fadd(lam,bias) term, and the FS/VS differ.  The
        # 'ftex_bias' token keeps is_ftexb (degenerate 1x1 CIS) from
        # matching ('ftexb' is not a substring).
        is_ftexbias = 'ftex_bias' in gfx
        # ftexq: fragment textureQueryLod — fs_tex_qlod runs
        # OpImageQueryLod(105): SAME quad-derivative lambda as ftexi but
        # coord = vcol.xy (pure smooth interp, no FragCoord) and the
        # result is {clamped lambda, raw lambda} -> vec4(l.x*0.25,
        # l.y*0.125+0.5,0,1), NO texel fetch.  Reuses the 3-mip image so
        # lec=min(le,(lvl-1)*16) has a real clamp range.
        is_ftexq = 'ftexq' in gfx
        # ftexpj: fragment projective EXPLICIT-lod — fs_texprojl runs
        # OpImageSampleProjExplicitLod(92) coord=(vcol.xy,vcol.z): W_TXJ
        # divides xy/z wave-wide then lod=0 -> mip0 LINEAR bilinear at
        # the DIVIDED coord, REPEAT wrap.  vs_texzw supplies a nonzero
        # varying vcol.z divisor.  Explicit lod -> NO quad derivatives,
        # so only covered pixels matter (unlike ftexi/ftexq).
        is_ftexpj = 'ftexpj' in gfx
        # ftexpi: fragment projective IMPLICIT-lod — fs_texproji runs
        # OpImageSampleProjImplicitLod(91) coord=(vcol.xy,vcol.z): W_TXJ
        # divides xy/z wave-wide THEN quad finite-differences the
        # DIVIDED coord -> lambda -> mip -> trilinear.  Combines the
        # ftexpj divide with the ftexi derivative/mip machinery; the
        # 3-mip REPEAT image + vs_texzw divisor are shared.
        is_ftexpi = 'ftexpi' in gfx
        # ftex_ary: fragment 2D-ARRAY explicit-lod — fs_tex_ary runs
        # OpImageSampleExplicitLod(88) coord=vec3(vcol.xy,vcol.w): W_TXJ
        # picks layer=RNE(coord.z)=RNE(vcol.w) in {0,1}, then lod=0 ->
        # mip0 LINEAR bilinear inside that layer.  vs_texzw supplies a
        # nonzero varying vcol.w layer selector; the 2 layers carry
        # DISTINCT texels so layer-select is observable (unlike the
        # committed degenerate ftexa which samples [tri_w]*2 layer0).
        # Explicit lod -> NO quad derivatives.
        is_ftexary = 'ftex_ary' in gfx
        # ftex_dref: fragment explicit-lod DEPTH-REFERENCE — fs_texshl
        # runs OpImageSampleDrefExplicitLod(90) coord=vec3(vcol.xy,
        # vcol.z): W_TXJ picks layer n/a (2D), quantizes dref->ref16
        # (D16_UNORM u16 domain), then lod=0 -> mip0 LINEAR PCF —
        # per-corner f_dcmp(ref16,depth16,LESS_OR_EQUAL) weighted into
        # a compare fraction.  vs_texsh supplies vcol.z=dref sweeping
        # [0.24,0.81]; the image is a 4x4 D16_UNORM depth map with
        # DISTINCT u16 texels.  Explicit lod -> NO quad derivatives.
        is_ftexdref = 'ftex_dref' in gfx
        # ftex_dri: fragment IMPLICIT-lod depth-reference — fs_texshi
        # runs OpImageSampleDrefImplicitLod(89) coord=vec3(vcol.xy,
        # vcol.z): quad finite-differences of coord.xy -> lambda -> le
        # -> mip (single-mip D16 clamps to 0) -> PCF compare.  Shares
        # the D16 image + compare sampler + vs_texsh dref varying with
        # ftex_dref via is_ftexd; the covered-pixel PCF output is
        # identical (single mip -> mip0) but the implicit opcode +
        # derivative path is exercised.
        is_ftexdri = 'ftex_dri' in gfx
        # ftex_dpi: fragment PROJ-implicit-lod depth-reference —
        # fs_texshpi runs OpImageSampleProjDrefImplicitLod(93):
        # W_TXJ divides coord.xy by vcol.w wave-wide, then quad
        # finite-differences of the DIVIDED coord -> lambda -> le ->
        # mip (single-mip D16 clamps to 0) -> PCF compare at the
        # divided texcoord.  Shares the is_ftexd D16+compare plumbing
        # but uses vs_texshw (nonzero vcol.w divisor) + fs_texshpi;
        # REPEAT wrap so divided coords >1 still hit real texels.
        is_ftexdpi = 'ftex_dpi' in gfx
        # ftex_dg: fragment DEPTH-REFERENCE GATHER — fs_texshg runs
        # OpImageDrefGather(97): gathers the 2x2 footprint around the
        # coord (CLAMP_TO_EDGE), each texel -> f_dcmp(ref16,depth16,
        # LESS_OR_EQUAL) -> wb[gi]=1.0/0.0 (NO filtering).  Shares the
        # is_ftexd D16+compare plumbing + vs_texsh dref varying; only
        # the FS opcode + oracle differ (integer footprint, not the
        # bilinear PCF).
        is_ftexdg = 'ftex_dg' in gfx
        # ftex_dpe: fragment PROJ-explicit-lod depth-reference —
        # fs_texshpe runs OpImageSampleProjDrefExplicitLod(94)
        # (textureProjLod ... Lod 0.0): identical divided-coord mip0
        # PCF to ftex_dpi but the Lod operand path (no derivatives).
        is_ftexdpe = 'ftex_dpe' in gfx
        is_ftexd = (is_ftexdref or is_ftexdri or is_ftexdpi or is_ftexdg
                    or is_ftexdpe)
        # ftexfetch: fragment OpImageFetch(95) — fs_texfetch runs
        # texelFetch(usampler2D, ivec2(gl_FragCoord.xy)&3, 0): integer
        # texel coord (NO normalized uv, NO filtering, NO wrap — bounds
        # check only) on a 4x4 R8G8B8A8_UINT map (vkfmt41/device fmt15,
        # 4xu8/texel).  Returns uvec4 raw uint8 -> vec4/255 output.
        # Reuses default vs_tex (coord is gl_FragCoord, not a varying)
        # + is_ftexm 4x4 extent; only format/upload/FS/oracle differ.
        is_ftexfetch = 'ftexfetch' in gfx
        # ftex_u32: fragment OpImageFetch(95) on R32_UINT — fs_texfetch32
        # runs texelFetch(usampler2D, ivec2(gl_FragCoord.xy)&3, 0) ->
        # uvec4(u32,0,0,1); the u32's 4 bytes spread into RGBA/255.
        # Single-channel uint32 (device fmt10, vkfmt98, ATTR=8 int 1-comp)
        # vs ftexfetch's 4xu8 — a different tx_decode arm (fmt10 packs
        # the whole u32 into fc[0], fc[3]=1).  Same BPP=4 16-word pitch
        # layout; 'ftex_u32' token avoids 'ftexfetch'/'ftexr'/'ftexb'
        # substring collisions.
        is_ftexu32 = 'ftex_u32' in gfx
        # ftex_rgba32: fragment OpImageFetch(95) on R32G32B32A32_UINT —
        # fs_tex_rgba32 runs texelFetch(usampler2D,...) -> uvec4 of four
        # uint32 channels, each normalized /2^32 -> RGBA.  bpp=16 ->
        # 4 words/texel (vs ftex_u32's 1), the last int-format decode
        # arm (fmt11, ATTR=11 4-comp uint).  'ftex_rgba32' token avoids
        # all substring collisions.
        is_ftexrgba32 = 'ftex_rgba32' in gfx
        # is_ftexm gates the shared multi-texel texture setup (extent,
        # per-vertex uv, texel payload) for NEAREST/LINEAR/REPEAT/MIRROR/
        # GATHER/F16/MIPLOD/IMPLICIT-LOD/QUERYLOD/FETCH.
        is_ftexm = (is_ftexn or is_ftexl or is_ftexr or is_ftexmir
                    or is_ftexc or is_ftexs or is_ftexgath or is_ftexh
                    or is_ftexlod or is_ftexi or is_ftexq or is_ftexpj
                    or is_ftexfetch or is_ftexbias or is_ftexu32
                    or is_ftexrgba32
                    or is_ftexpi or is_ftexary or is_ftexd)
        # CLAMP_TO_BORDER borderColor selector (raw VkBorderColor):
        # ftexc=5 INT_OPAQUE_WHITE, ftexc2=4 FLOAT_OPAQUE_WHITE (probes the
        # f_bord16 decode), ftexcb=2 FLOAT_OPAQUE_BLACK, ftexct=0
        # FLOAT_TRANSPARENT_BLACK.  Oracle maps {4,5}->white, {2,3}->black,
        # {0,1}->transparent (the real Vulkan enum order).
        ftex_bc = ((4 if 'ftexc2' in gfx else
                    2 if 'ftexcb' in gfx else
                    0 if 'ftexct' in gfx else 5)
                   if is_ftexc else 0)
        # line: LINE_LIST topology — 2 vertices, 1px Bresenham walk with
        # flat colour from vertex 0 (the g6lc_apu_rast S_LN_* path)
        is_line = 'line' in gfx
        # lstrip: LINE_STRIP — p_q advances by 1 so a 3-vertex strip chains
        # two Bresenham segments (v0->v1 then v1->v2); same flat colour
        is_lstrip = 'lstrip' in gfx
        # polyln: POLYGON_MODE_LINE — the triangle's 3 edges walk the
        # S_LN_* Bresenham via the le_q edge cursor (v0->v1->v2->v0);
        # runs before S_PR_AREA so no face culling applies
        is_polyln = 'polyln' in gfx
        # polypnt: POLYGON_MODE_POINT — one degenerate point->itself
        # Bresenham per vertex (l0_w==l1_w) plus the per-vertex FS-input
        # re-fetch; coverage is the 3 vertex pixels
        is_polypnt = 'polypnt' in gfx
        # lgpnt: POLYGON_MODE_POINT + largePoints — 'polypnt' selects the
        # triangle topology + polygonMode=POINT and 'lgpt' the PointSize-
        # writing VS (vs_pos3_lgpt.spv), so each of the 3 vertices
        # rasterizes as its own s x s square read from record slot 9.
        is_lgpnt = is_polypnt and is_lgpt
        # wline: VK_DYNAMIC_STATE_LINE_WIDTH — vkCmdSetLineWidth drives a
        # >1px lineWidth (wideLines); the create-info stays at the bounded
        # 1.0 and the raster expands each Bresenham step into a
        # perpendicular band (f_line_w clamps to [1,64]).  'wline' contains
        # 'line' so the same name also selects LINE_LIST.
        is_wline = 'wline' in gfx
        # sline: STATIC create-info lineWidth>1 — the same wide-line band
        # as wline but carried on VkPipelineRasterizationStateCreateInfo
        # .lineWidth (ObjPay w70) instead of a dynamic override, so no
        # VK_DYNAMIC_STATE_LINE_WIDTH is declared and no vkCmdSetLineWidth
        # is emitted.  'sline' contains 'line' -> LINE_LIST topology too.
        is_sline = 'sline' in gfx
        is_tex = is_vtex or is_ftex
        # vs_pos3/fs_vcol forward the vertex alpha into FS out; the
        # passthru/flat pair forces a=1 and cannot see a blend
        vs_spv = [w[0] for w in struct.iter_unpack(
            '<I', (spvd / ('vs_cts_vidx.spv' if is_vidx else
                          'vs_pos3_lgpt.spv' if is_lgpnt else
                          'vs_cts_lgpt.spv' if is_lgpt else
                          'vs_cts_pbvb.spv' if is_pts else
                          'vs_inst.spv' if is_inst else
                          'vs_texlod.spv' if is_vtex else
                          'vs_texshw.spv' if (is_ftexdpi or is_ftexdpe)
                          else 'vs_texsh.spv' if is_ftexd else
                          'vs_texbias.spv' if is_ftexbias else
                          'vs_texzw.spv' if (is_ftexpj or is_ftexpi
                                             or is_ftexary)
                          else 'vs_tex.spv' if is_ftex else
                          'vs_uintcol.spv' if is_vattr8uint else
                          'vs_sintcol.spv' if is_vattr8sint else
                          'vs_u16ucol.spv' if is_vattr16uint else
                          'vs_s16col.spv' if is_vattr16sint else
                          'vs_u32col.spv' if is_vattr32uint else
                          'vs_s32col.spv' if is_vattr32sint else
                          'vs_pos3.spv' if is_blend or is_lop or is_bop
                          or is_bfac or is_wide
                          or is_kill
                          or is_killfn or is_fncall or is_depth or is_gradlike
                          or is_stencil
                          or is_line or is_lstrip or is_polyln
                          or is_polypnt
                          else 'vs_uvc.spv' if is_deriv2
                          else 'vs_clip.spv' if is_persp or is_dclamplike
                          else 'vs_passthru.spv')).read_bytes())]
        # fsubo: the FS reads its colour from a UBO bound at the GRAPHICS
        # bind point (CTS binding_model.*.graphics shape)
        is_fsubo = 'fsubo' in gfx
        is_fsubocopy = 'fsubocopy' in gfx
        # fsubopush: same single-UBO fragment read as fsubo but the
        # descriptor reaches the draw through vkCmdPushDescriptorSet
        # (push overlay) instead of vkCmdBindDescriptorSets — the only
        # end-to-end execution coverage of the D-PUSH device path.
        # 'fsubopush' contains 'fsubo' so is_fsubo/has_fs_buffer/fs_ubo.spv
        # all inherit; is_fsubocopy stays False (no 'fsubocopy' substring).
        is_fsubopush = 'fsubopush' in gfx
        # ftexpush: same 1x1 COMBINED_IMAGE_SAMPLER fragment texture read
        # as base ftex but the image descriptor reaches the draw through
        # vkCmdPushDescriptorSet (push overlay) instead of
        # vkCmdBindDescriptorSets — end-to-end coverage of the D-PUSH
        # image resolve arms (StPdImg*/StPdMip/StPdSmp*) feeding W_TX.
        # 'ftexpush' contains 'ftex' so is_ftex/fs_tex_implicit.spv/the
        # is_tex setup all inherit; no other ftex* variant substring
        # matches, and it carries neither 'fsubo' nor 'gpush'.
        is_ftexpush = 'ftexpush' in gfx
        has_fs_buffer = is_fsubo or is_interlock
        fs_buffer_type = 7 if is_interlock else 6
        fs_buffer_bytes = 80 if is_interlock else 16
        fs_spv = [w[0] for w in struct.iter_unpack(
            '<I', (spvd / ('fs_ubo_array.spv' if is_fsubocopy else
                          'fs_ubo.spv' if is_fsubo else
                          'fs_pcoord.spv' if is_pcoord else
                          'fs_white.spv' if is_pts else
                          'fs_deriv.spv' if is_deriv else
                          'fs_deriv2.spv' if is_deriv2 else
                          'fs_demote_deriv.spv' if is_demdrv else
                          'fs_mrt8.spv' if is_mrt8 else
                          'fs_mrt4.spv' if is_mrt4 else
                          'fs_mrt3.spv' if is_mrt3 else
                          'fs_mrt.spv' if is_mrt else
                          'fs_color.spv' if is_fcolor else
                          'fs_r32u.spv' if is_r32u else
                          'fs_rgba8u.spv' if is_rgba8uint else
                          # gpush: dedicated push-constant FS — must precede
                          # fs_vcol, which the is_bop (forced by is_bloff)
                          # catch-all would otherwise claim first.
                          'fs_push.spv' if is_gpush else
                          'fs_vcol.spv' if is_persp or is_dclamplike
                          or is_blend or is_lop or is_bop or is_bfac
                          or is_wide
                          or is_line or is_lstrip or is_polyln or is_polypnt
                          or is_depth or is_gradlike or is_stencil
                          else
                          'fs_tex_ary.spv' if is_ftexary else
                          'fs_texshpi.spv' if is_ftexdpi else
                          'fs_texshpe.spv' if is_ftexdpe else
                          'fs_texshg.spv' if is_ftexdg else
                          'fs_texshl.spv' if is_ftexdref else
                          'fs_texshi.spv' if is_ftexdri else
                          'fs_tex_array.spv' if is_ftexa else
                          'fs_tex_gather.spv' if (is_ftexg or is_ftexgath)
                          else
                          'fs_tex_bias.spv' if (is_ftexb or is_ftexbias)
                          else
                          'fs_texlod.spv' if is_ftexlod else
                          'fs_mip.spv' if is_ftexi else
                          'fs_tex_qlod.spv' if is_ftexq else
                          'fs_texprojl.spv' if is_ftexpj else
                          'fs_texproji.spv' if is_ftexpi else
                          'fs_texfetch.spv' if is_ftexfetch else
                          'fs_texfetch32.spv' if is_ftexu32 else
                          'fs_tex_rgba32.spv' if is_ftexrgba32 else
                          'fs_tex_implicit.spv' if is_ftex else
                          'fs_kill_fn.spv' if is_killfn else
                          'fs_kill.spv' if is_kill else
                          'fs_fncall.spv' if is_fncall else
                          'fs_flat.spv')).read_bytes())]
        if is_interlock:
            with tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / 'history.spv'
                subprocess.run(['glslangValidator', '-V', '--target-env', 'vulkan1.2',
                                spvd / 'fs_interlock_history.frag', '-o', path], check=True)
                subprocess.run(['spirv-val', '--target-env', 'vulkan1.2', path], check=True)
                fs_spv = [w for w, in struct.iter_unpack('<I', path.read_bytes())]
        X = {k: 0x4000_0000_1000 + i * 0x1000_0001 for i, k in enumerate(
            ('inst', 'pd', 'dev', 'queue', 'imem', 'img', 'view', 'rp',
             'fb', 'sm_vs', 'sm_fs', 'pl', 'gp', 'vmem', 'vb', 'vb2',
             'rmem', 'rb', 'cp', 'cb', 'fen', 'ib2',
             'ubo', 'dsl', 'dp', 'ds', 'ds_src',
             'timg', 'tview', 'smp', 'tmem',
             'dimg', 'dview', 'dmem', 'rb2', 'rb2mem',
             # mrt second colour attachment (appended last so the
             # index-derived handles of every existing key are unchanged)
             'img2', 'view2', 'imem2', 'rb3', 'rb3mem',
             # mrt3 third colour attachment (appended after rb3mem so
             # every existing key's index-derived handle is unchanged)
             'img3', 'view3', 'imem3', 'rb4', 'rb4mem',
             # mrt4 fourth colour attachment (appended last)
             'img4', 'view4', 'imem4', 'rb5', 'rb5mem',
             # secnd secondary command buffer (appended last so every
             # existing key's index-derived handle is unchanged)
             'cb2',
             # mrt8 attachments 4..7 (appended after cb2 so every
             # existing key's index-derived handle is unchanged):
             # att a (a>=1) -> img{a+1}/view{a+1}/imem{a+1}/rb{a+2}/
             # rb{a+2}mem, so att4..7 need img5..8/view5..8/imem5..8/
             # rb6..9/rb6mem..9mem.
             'img5', 'view5', 'imem5', 'rb6', 'rb6mem',
             'img6', 'view6', 'imem6', 'rb7', 'rb7mem',
             'img7', 'view7', 'imem7', 'rb8', 'rb8mem',
             'img8', 'view8', 'imem8', 'rb9', 'rb9mem',
             # msaa resolve target (appended last so every existing
             # key's index-derived handle is unchanged): a 1x colour
             # image vkCmdResolveImage writes the MSAA attachment into,
             # then the readback copies it instead of the MSAA source.
             'rimg', 'rview', 'rimem',
             # msaa i2i copy destination (appended last): a second
             # multisampled image vkCmdCopyImage fills from the
             # attachment; the resolve then reads it instead.
             'ximg', 'ximem'))}
        RES_BLOB0 = 200

        CW = CH = 64                     # color attachment extent
        # packed CopyImageToBuffer footprint: the readback buffer and
        # its backing memory must hold CH rows of CW*cbpp bytes.  The
        # sub-word formats pack several texels into each 32-bit word
        # while rgba16f is a full 8-byte beat per pixel; floor at the
        # RGBA8 size so smaller formats keep the historical allocation.
        cbpp = (8 if is_rgba16f else 2 if is_rg8un else
                1 if is_r8un else 4)
        rb_bytes = max(0x4000, CW * CH * cbpp)
        # spec-CCW winding: negative framebuffer shoelace (the same
        # geometric triangle and colour as before, verts 1/2 swapped)
        TRI = [(-0.5, -0.5, 0.5, 1.0),
               (0.0, 0.5, 0.5, 1.0),
               (0.5, -0.5, 0.5, 1.0)]
        # ue_gpos_blend_1: same triangle, alpha 0.75 over a grey clear
        # with SRC_ALPHA/ONE_MINUS_SRC_ALPHA on every channel — the
        # first end-to-end pColorBlendState coverage (ue_gpos_tri_1
        # sends pColorBlendState=None).
        # lopx src colour: (1.0,0.5,0.25,0.75) -> distinct UNORM8 bytes
        # so the XOR against the clear dst exercises every channel.
        # vattr8u/vattr8uint: the stored vertex bytes are u8x4; the
        # gather decodes each as fp32(b)*fp32(1/255) (K255=0x3B808081)
        # for UNORM, or copies raw u8 for UINT which vs_uintcol then
        # scales by the same fp32(1/255) — either way COL holds the
        # decoded f32 the VS/oracle interpolate, matching RTL's
        # S_GA_U8I/U8M/U8S (UNORM) or integer-load+convert (UINT) chain.
        if is_vattr8u or is_vattr8uint:
            _K8 = struct.unpack('<f', struct.pack('<I', 0x3B808081))[0]
            _C8 = (200, 100, 50, 128)          # stored u8 R,G,B,A bytes
            COL = tuple(_f32(_f32(b) * _K8) for b in _C8)
        elif is_vattr16u or is_vattr16uint:
            # R16G16B16A16_UNORM decodes fp32(u16)*K16 in the gather;
            # _UINT delivers the same raw u16 to vs_u16ucol which does
            # the identical *K16 scale -> same COL either way.
            _K16 = struct.unpack('<f', struct.pack('<I', 0x37800080))[0]
            # stored u16 = k*257 -> decodes to exactly k/255
            _W16 = (180 * 257, 60 * 257, 220 * 257, 90 * 257)
            COL = tuple(_f32(_f32(w) * _K16) for w in _W16)
        elif is_vattr16sint:
            # R16G16B16A16_SINT: same stored u16 bits as vattr16u but the
            # gather sign-extends each to s16->s32 (no normalise) into an
            # ivec4 vs_s16col reads; vcol=(vec4(col)+32768)*(1/65535)
            # re-centres signed [-32768,32767] onto [0,1].  sext(w)+32768
            # == (w-32768 if w>=32768 else w+32768); convert/add exact so
            # only the *K16 multiply rounds.
            _K16 = struct.unpack('<f', struct.pack('<I', 0x37800080))[0]
            _W16 = (180 * 257, 60 * 257, 220 * 257, 90 * 257)
            _D16 = tuple((w - 32768) if w >= 32768 else (w + 32768)
                         for w in _W16)
            COL = tuple(_f32(_f32(d) * _K16) for d in _D16)
        elif is_vattr32uint:
            # R32G32B32A32_UINT: the gather copies raw u32 (zero-extended)
            # into the uvec4 vs_u32col reads; vcol=vec4(col)*2^-32.
            # Stored u32 = k*2^24 -> f32 exact -> *2^-32 lands on exactly
            # k/256, so COL = k/256 with no rounding at all.
            _K32 = struct.unpack('<f', struct.pack('<I', 0x2F800000))[0]
            _U32 = (180 << 24, 60 << 24, 220 << 24, 90 << 24)
            COL = tuple(_f32(_f32(u) * _K32) for u in _U32)
        elif is_vattr32sint:
            # R32G32B32A32_SINT: same stored u32 bit patterns as
            # vattr32uint but read as signed s32 into the ivec4
            # vs_s32col reads; vcol=(vec4(col)+2^31)*2^-32.  Adding 2^31
            # to a signed s32 flips the top bit, so s32+2^31 ==
            # (stored ^ 0x80000000); convert/add exact so only *2^-32
            # (an exact power of two) applies — COL lands on
            # (B^0x80000000)/2^32 with the mixed-sign patterns giving
            # genuine sign coverage.
            _K32 = struct.unpack('<f', struct.pack('<I', 0x2F800000))[0]
            _U32 = (180 << 24, 60 << 24, 220 << 24, 90 << 24)
            COL = tuple(_f32(_f32(b ^ 0x80000000) * _K32) for b in _U32)
        elif is_vattr8sn:
            _K127 = struct.unpack('<f', struct.pack('<I', 0x3C010204))[0]
            _S8 = (100, 32, 127, 128)         # stored u8 R,G,B,A bytes
            def _sn8(b):
                s = b - 256 if b >= 128 else b          # sign-extend
                d = _f32(_f32(s) * _K127)
                return _f32(-1.0) if d < _f32(-1.0) else d
            COL = tuple(_sn8(b) for b in _S8)
        elif is_vattr16sn:
            _Ksn = struct.unpack('<f', struct.pack('<I', 0x38000100))[0]
            # stored u16 patterns (0x8000 = -32768 two's complement)
            _N16 = (0x5FFF, 0x1FFF, 0x7FFF, 0x8000)
            def _sn16(h):
                s = h - 65536 if h >= 32768 else h      # sign-extend
                d = _f32(_f32(s) * _Ksn)
                return _f32(-1.0) if d < _f32(-1.0) else d
            COL = tuple(_sn16(h) for h in _N16)
        elif is_vattr16f:
            # stored u16 = IEEE binary16 patterns; f_f16_f32 decodes
            # normals exactly and flushes subnormals to signed zero —
            # mirrors g6lc_apu_rast f_f16_f32 bit-for-bit.
            _F16 = (0x3A00, 0x3555, 0x3C00, 0x3600)   # 0.75,~0.333,1.0,0.375
            def _h2f(h):
                s = (h >> 15) & 1
                e = (h >> 10) & 0x1F
                m = h & 0x3FF
                if e == 0:
                    return -0.0 if s else 0.0
                if e == 0x1F:
                    if m == 0:
                        return float('-inf') if s else float('inf')
                    return float('nan')
                v = (1.0 + m / 1024.0) * (2.0 ** (e - 15))
                return -v if s else v
            COL = tuple(_f32(_h2f(h)) for h in _F16)
        elif is_vattrrgb8u:
            # R8G8B8_UNORM: three stored u8 R,G,B; the missing alpha is
            # the gather's (0,0,0,1) fill -> 1.0f.
            _K8 = struct.unpack('<f', struct.pack('<I', 0x3B808081))[0]
            _C8 = (180, 60, 220)                  # stored u8 R,G,B bytes
            COL = tuple(_f32(_f32(b) * _K8) for b in _C8) + (_f32(1.0),)
        elif is_vattrrg8u or is_vattr8u1:
            # R8G8_UNORM (nc=2) / R8_UNORM (nc=1): the leading bytes
            # decode; trailing components and alpha come from the
            # gather's (0,0,0,1) fill.
            _K8 = struct.unpack('<f', struct.pack('<I', 0x3B808081))[0]
            _C8 = (180, 60) if is_vattrrg8u else (220,)
            _dec = [_f32(_f32(b) * _K8) for b in _C8]
            _dec += [_f32(0.0)] * (3 - len(_dec))
            COL = tuple(_dec) + (_f32(1.0),)
        elif is_vattr8sint:
            # R8G8B8A8_SINT: same stored u8x4 bytes as vattr8u/uint but
            # the gather sign-extends each s8 (raw int, no normalise)
            # into the ivec4 vs_sintcol reads; vcol=(vec4(col)+128)*(1/255)
            # re-centres signed [-128,127] onto [0,255] before the *K8
            # scale.  sext(b)+128 == (b-128 if b>=128 else b+128); the
            # convert/add are exact so only the *K8 multiply rounds.
            _K8 = struct.unpack('<f', struct.pack('<I', 0x3B808081))[0]
            _C8 = (200, 100, 50, 128)          # stored u8 R,G,B,A bytes
            _D8 = tuple((b - 128) if b >= 128 else (b + 128) for b in _C8)
            COL = tuple(_f32(_f32(d) * _K8) for d in _D8)
        else:
            COL = (1.0, 0.5, 0.25, 0.75) if is_lop else \
                (1.0, 0.0, 0.0, 0.75) if is_blend else \
                (0.5, 0.25, 0.75, 0.625) if is_bop or is_bfac else \
                (0.2, 0.4, 0.6, 1.0)
        # grad: per-vertex distinct colours (draw order) — primaries +
        # distinct alpha so the smooth vcol varying exercises all four
        # interpolated channels; the oracle permutes these with the
        # rasterizer's area<0 vertex swap.
        GRAD_COLS = [(1.0, 0.0, 0.0, 1.0),
                     (0.0, 1.0, 0.0, 0.5),
                     (0.0, 0.0, 1.0, 0.25)]
        # deriv: fullscreen triangle in clip coords — hypotenuse x+y=3
        # keeps the whole [-1,1]^2 viewport interior (corner (1,1) sums
        # to 2 < 3) so every 2x2 quad is complete; fb extent reaches
        # clip 4 -> 160, well inside the 16.8 edge range.  CW winding
        # (negative fb shoelace) keeps it front-facing under cull=BACK.
        DERIV_POS = [(-1.0, -1.0, 0.5, 1.0),
                     (-1.0, 4.0, 0.5, 1.0),
                     (4.0, -1.0, 0.5, 1.0)]
        # deriv colours amplified ~48x so the per-pixel derivative slopes
        # (~0.3) land mid-UNORM instead of quantising to a constant —
        # keeps all four derivative ops bit-sensitive.  Post-swap fb
        # corners: (0,0)->GC0 low, (160,0)->GC2 r+b, (0,160)->GC1 r+g+a.
        DERIV_COLS = [(0.0, 0.0, 0.0, 0.0),
                      (48.0, 48.0, 0.0, 48.0),
                      (48.0, 0.0, 48.0, 0.0)]
        # deriv2: TWO varyings over the same fullscreen tri.  vuv (vec2)
        # comes from the uv attribute and feeds fwidth(vuv)*8 -> o.rg;
        # vc (vec4) comes from the c attribute and feeds
        # dFdx(vc.r)*4+0.5 -> o.b.  uv spans 0..2 in both components so
        # both fwidth channels carry a real gradient; c.r spans 0..8 so
        # the coarse dFdx lands mid-UNORM.  o.a is constant 1.0.
        DERIV2_UV = [(0.0, 0.0), (2.0, 0.0), (0.0, 2.0)]
        DERIV2_C  = [(0.0, 0.0, 0.0, 0.0),
                     (8.0, 4.0, 0.0, 8.0),
                     (0.0, 0.0, 8.0, 0.0)]
        # persp: vec3 pos attribute; vs_clip maps it to clip
        # (x, y, 0.5*z+0.5, -z) so w=-z is {1.0,0.6,0.8} — non-constant
        # -> perspective-correct interpolation (1/w {1.0,1.67,1.25}).
        # pos.z stays negative so w>0 (no mirrored divide); the divided
        # ndc triangle keeps good coverage.  GRAD_COLS reused for the
        # smooth vcol signal.
        PERSP_POS = [(-0.5, -0.5, -1.0),
                     (-0.5,  0.6, -0.8),
                     ( 0.6, -0.5, -0.6)]
        PERSP_CLIP = [(x, y, 0.5 * z + 0.5, -z)
                      for (x, y, z) in PERSP_POS]
        # depthClamp geometry: pos.z=-0.2 -> clip (x,y,0.4,0.2), ndc z=2
        # (beyond far).  pos.xy in [-0.16,0.16] -> ndc +-0.8 coverage.
        DCLAMP_POS = [(-0.16, -0.16, -0.2),
                      (-0.16,  0.16, -0.2),
                      ( 0.16, -0.16, -0.2)]
        DCLAMP_CLIP = [(x, y, 0.5 * z + 0.5, -z)
                       for (x, y, z) in DCLAMP_POS]
        # vertex stride 24: {RG32 pos @0, RGBA32 col @8}
        # vbwide: same attributes split across two buffers — binding 0
        # is positions only (stride 8) and the colour attribute rides
        # binding 4 (stride 16); bindings 1..3 are bound but unused
        vb_words = []
        vb2_words = []
        if is_interlock:
            # 17 quads cross the 64-record limit. Use exactly representable
            # constant varyings and keep two canaries inside the binding.
            history = [0x13579bdf] + [0xdeadbeef] * 19
            for token in range(1, 18):
                for x, y, _, _ in TRI:
                    vb_words.extend(map(f32b, (x, y, token / 32, 0, 0, 1)))
        elif is_dpair:
            # vec3-pos stride 32 {pos.xyz@0, pad@12, col.rgba@16}: two
            # triangles share the TRI xy footprint — near (z=0.25, red)
            # and far (z=0.75, blue).  LESS draws near first (verts 0-2)
            # then far (3-5); GREATER reverses so the larger depth is
            # committed first.  The *_off twins disable the test so the
            # last-drawn tri wins — the A/B that proves the compare.
            NEAR_C = (1.0, 0.0, 0.0, 1.0)
            FAR_C = (0.0, 0.0, 1.0, 1.0)
            _dp_first = ((dp_z_far, FAR_C) if dp_far_first
                         else (dp_z_near, NEAR_C))
            _dp_second = ((dp_z_near, NEAR_C) if dp_far_first
                          else (dp_z_far, FAR_C))
            for (_dz, _dc) in (_dp_first, _dp_second):
                for (_vx, _vy, _vz0, _vw) in TRI:
                    vb_words += [f32b(_vx), f32b(_vy), f32b(_dz), 0] + \
                        [f32b(c) for c in _dc]
        elif is_persp:
            # vec3-pos stride 32 {pos.xyz@0, pad@12, col.rgba@16}: vs_clip
            # turns pos into clip (x,y,0.5z+0.5,-z) so w varies per
            # vertex -> perspective-correct interpolation.
            for (_px_, _py_, _pz_), _pc in zip(PERSP_POS, GRAD_COLS):
                vb_words += [f32b(_px_), f32b(_py_), f32b(_pz_), 0] + \
                    [f32b(c) for c in _pc]
        elif is_dclamplike:
            # vec3-pos stride 32 {pos.xyz@0, pad@12, col.rgba@16}: vs_clip
            # clip=(x,y,0.4,0.2) -> ndc z=2 beyond far; constant COL keeps
            # the covered colour flat for the clip-vs-clamp A/B.
            for _p in DCLAMP_POS:
                vb_words += [f32b(_p[0]), f32b(_p[1]), f32b(_p[2]), 0] + \
                    [f32b(c) for c in COL]
        elif is_line or is_lstrip:
            # LINE_LIST (2 verts) / LINE_STRIP (3 verts) {pos.xy@0,
            # col@8} stride 24.  The endpoints are picked in
            # framebuffer-pixel space so the rasterizer's vxi>>>8 lands on
            # clean integer pixels for the Bresenham oracle; fb pixel px
            # centre = px+0.5 maps to clip = (px+0.5)/32 - 1 under
            # VP=(0,0,64,64).  The strip bends at the shared vertex so
            # the two chained segments are distinguishable.
            L_PIX = ([(10, 10), (50, 30)] if is_line else
                     [(10, 10), (50, 30), (10, 50)])
            L_CLIP = []
            for (px_, py_) in L_PIX:
                cx = (px_ + 0.5) / 32.0 - 1.0
                cy = (py_ + 0.5) / 32.0 - 1.0
                L_CLIP.append((cx, cy, 0.0, 1.0))
                vb_words += [f32b(cx), f32b(cy)]
                vb_words += [f32b(c) for c in COL]
        elif is_gradlike:
            # {pos.xy@0, col.rgba@8} stride 24 — same layout as the
            # standard tri but each vertex carries a DISTINCT colour so
            # the smooth vcol varying interpolates a real gradient.
            # deriv swaps TRI for a fullscreen triangle (clip coords
            # covering fb [0,64]^2) so all 2x2 quads are complete.
            _gpos = (DERIV_POS if is_deriv or is_demdrv else TRI)
            _gcols = (DERIV_COLS if is_deriv or is_demdrv else GRAD_COLS)
            for (_vx, _vy, _vz, _vw), _gc in zip(_gpos, _gcols):
                vb_words += [f32b(_vx), f32b(_vy)]
                vb_words += [f32b(c) for c in _gc]
        elif is_deriv2:
            # {pos.xy@0, uv.xy@8, c.rgba@16} stride 32 — three attributes
            # over the fullscreen tri; pos.xy is clip-space, uv feeds
            # vuv and c feeds vc (both smooth varyings).
            for (_vx, _vy, _vz, _vw), (_uu, _vv), _cc in zip(
                    DERIV_POS, DERIV2_UV, DERIV2_C):
                vb_words += [f32b(_vx), f32b(_vy),
                             f32b(_uu), f32b(_vv)]
                vb_words += [f32b(c) for c in _cc]
        else:
            # ftexn texture table: 4x4 RGBA8, texel(x,y) packed
            # R|G<<8|B<<16|A<<24 encodes (x*60, y*60, 128, 255) so the
            # sampled image is a recognisable texel grid; per-vertex uv
            # spans [0,1] so vcol.xy interpolates across all 16 texels.
            # uv avoids the 0.25/0.5/0.75 cell boundaries at the verts.
            TEX_W = TEX_H = 4 if is_ftexm else 1
            TEX_UV = ([(-0.4, -0.4), (1.4, 0.6), (0.6, 1.4)]
                      if (is_ftexr or is_ftexmir or is_ftexc) else
                      # ftex_lod: keep interpolated u,v >= ~0.3 so the
                      # 2x2 mip1 8.8 coord floor(u*512-128) stays >=0,
                      # avoiding the negative-su >>8/>>>8 divergence that
                      # gates ftexw/ftex_lb; mip2 is 1x1 (always clamps).
                      [(0.3, 0.3), (0.75, 0.9), (0.9, 0.45)]
                      if is_ftexlod else
                      # ftex_ary: vcol.w=0.3+uv.y is the array layer
                      # selector; uv.y in [0,0.45] -> w in [0.3,0.75]
                      # straddles the 0.5 RNE boundary near mid-triangle
                      # so BOTH layers get real coverage.
                      [(0.2, 0.0), (0.5, 0.45), (0.8, 0.0)]
                      if is_ftexary else
                      # ftex_bias: coord=vcol.xy=uv spans [0.3,0.9] (all
                      # >=0.3 keeps the 2x2/1x1 mip su>=0, avoiding the
                      # negative-su wall) so quad derivatives give a
                      # nonzero base lambda; uv.y in [0.3,0.9] ->
                      # bias=(0.6-uv.y)*4 in [-1.2,+1.2] crosses zero.
                      [(0.3, 0.3), (0.9, 0.7), (0.7, 0.9)]
                      if is_ftexbias else
                      [(0.125, 0.125), (0.5, 0.875), (0.875, 0.125)]
                      if is_ftexm else [(0.5, 0.5)] * 3)
            TEX_TEXELS = [((x * 60) | ((y * 60) << 8) | (128 << 16) |
                           (255 << 24))
                          for y in range(TEX_H) for x in range(TEX_W)] \
                if is_ftexm else []
            # ftexh: RGBA16F texels — 4 fp16 channels = 8B = two u32
            # words (w0=R|G<<16, w1=B|A<<16).  Quarter/half fp16 values
            # are exact; R,G vary per-texel, B=0.5 A=1.0 const.
            TEX16 = [((f16pack(x * 0.25) | (f16pack(y * 0.25) << 16)),
                      (f16pack(0.5) | (f16pack(1.0) << 16)))
                     for y in range(TEX_H) for x in range(TEX_W)] \
                if is_ftexh else []
            # ftex_lod: 3-mip RGBA8 chain 4x4->2x2->1x1.  _mtel(m,x,y)
            # packs a distinct word per (mip,texel) — B channel steps by
            # mip so the trilinear m0/m1/fw blend is observable.  All
            # levels share pitch=16 words (align(dim*4,64)=64B).
            def _mtel(m, x, y):
                return ((x * 0x40 + m * 0x30) & 0xFF |
                        ((y * 0x40 + m * 0x50) & 0xFF) << 8 |
                        ((m * 0x60 + (x + y) * 0x10) & 0xFF) << 16 |
                        0xFF000000)
            MIP_DIM = [max(1, TEX_W >> m) for m in range(3)] \
                if (is_ftexlod or is_ftexi or is_ftexq or is_ftexpi
                    or is_ftexbias) \
                else []
            # ftex_ary: 2-layer array texel — DISTINCT per (layer,x,y)
            # so the RNE layer select is observable (unlike ftexa's
            # uniform [tri_w]*2).  byte0=R steps by x+layer, byte1=G by
            # y+layer, byte2=B by (x+y)+layer; byte3=A=0xFF (UNORM8).
            def _atel(_l, _x, _y):
                return (((_x * 0x55 + _l * 0x80) & 0xFF) |
                        ((_y * 0x66 + _l * 0x40) & 0xFF) << 8 |
                        (((_x + _y) * 0x44 + _l * 0x20) & 0xFF) << 16 |
                        0xFF000000)
            # ftex_dref: D16_UNORM depth texel — u16 normalized depth,
            # monotonic x/y gradient so the LESS_OR_EQUAL compare
            # boundary cuts across the map (PCF fraction varies).
            def _dtel(_x, _y):
                return (3000 + _x * 13000 + _y * 7000) & 0xFFFF
            # ftexfetch: R8G8B8A8_UINT texel — 4 raw uint8 channels,
            # each a distinct function of (x,y) so the fetched uvec4
            # identifies the exact texel address (no *0x101 unorm).
            def _utel(_x, _y):
                return (((_x * 0x3C + _y * 0x05) & 0xFF) |
                        (((_y * 0x3C + _x * 0x07) & 0xFF) << 8) |
                        (((_x * 0x11 + _y * 0x17) & 0xFF) << 16) |
                        (((0xF0 - _x * 0x14 - _y * 0x0C) & 0xFF) << 24))
            # ftex_u32: R32_UINT texel — ONE uint32 per texel (bpp=4,
            # 1 word).  The 4 bytes are distinct functions of (x,y) so
            # the fetched u32's every byte is observable after the FS
            # spreads them into RGBA.
            def _u32tel(_x, _y):
                return (((_x * 0x9E + _y * 0x11) & 0xFF) |
                        (((_y * 0x5B + _x * 0x07) & 0xFF) << 8) |
                        (((_x * 0x3D + _y * 0x29) & 0xFF) << 16) |
                        (((0x80 + _x * 0x1F + _y * 0x0D) & 0xFF) << 24))
            # ftex_rgba32: R32G32B32A32_UINT texel — 4 u32 channel words
            # (bpp=16, 4 words/texel).  Each channel's u32 has a distinct
            # high byte (the part the /2^32 normalize surfaces as u8)
            # plus varied low bytes, so channel separation, the
            # little-endian u32 assembly, and per-texel fetch are all
            # observable.
            def _rgba32tel(_x, _y):
                def _ch(_s):
                    return (((_x * (0x9E + _s * 0x11) +
                              _y * (0x13 + _s * 0x07)) & 0xFF) |
                            (((_y * (0x5B + _s * 0x0D) +
                               _x * (0x07 + _s * 0x03)) & 0xFF) << 8) |
                            (((_x * (0x3D + _s * 0x17) +
                               _y * (0x29 + _s * 0x05)) & 0xFF) << 16) |
                            (((0x80 + _x * (0x1F + _s * 0x09) +
                               _y * (0x0D + _s * 0x03)) & 0xFF) << 24))
                return (_ch(0), _ch(1), _ch(2), _ch(3))
            for _vi, (vx_, vy_, _vz, _vw) in enumerate(TRI):
                if is_tex:
                    # {pos.xy @0, uv.xy @1} stride 16; uv is constant —
                    # the 1x1 texture makes the sampled colour uv-independent
                    vb_words += [f32b(vx_), f32b(vy_),
                                 f32b(TEX_UV[_vi][0]),
                                 f32b(TEX_UV[_vi][1])]
                elif is_wide:
                    vb_words += [f32b(vx_), f32b(vy_)]
                    vb2_words += [f32b(c) for c in COL]
                else:
                    vb_words += [f32b(vx_), f32b(vy_)]
                    if is_vattr8u or is_vattr8uint or is_vattr8sint:
                        # R8G8B8A8_UNORM/_UINT/_SINT colour at byte
                        # offset 8 = word 2: one packed u8x4
                        # (R|G<<8|B<<16|A<<24) then three pad words to
                        # keep the 24 B stride.  The format code
                        # (37/41/42) selects normalise vs raw-int
                        # (zero/sign-extend) decode, not the packing.
                        vb_words += [(_C8[0] | (_C8[1] << 8) |
                                      (_C8[2] << 16) | (_C8[3] << 24)),
                                     0, 0, 0]
                    elif is_vattr16u or is_vattr16uint or is_vattr16sint:
                        # R16G16B16A16_UNORM/_UINT/_SINT colour at byte
                        # offset 8: two u16 words {R|G<<16, B|A<<16} at
                        # words 2-3 then two pad words to keep the 24 B
                        # stride (the format code selects the decode).
                        vb_words += [(_W16[0] | (_W16[1] << 16)),
                                     (_W16[2] | (_W16[3] << 16)),
                                     0, 0]
                    elif is_vattr32uint or is_vattr32sint:
                        # R32G32B32A32_UINT/_SINT colour at byte offset
                        # 8: four raw 32-bit components, one word each
                        # at words 2-5 — 16 bytes fills the rest of the
                        # 24 B stride exactly (no packing, no pad; the
                        # format code selects zero- vs sign-extend read).
                        vb_words += list(_U32)
                    elif is_vattr8sn:
                        # R8G8B8A8_SNORM colour at byte offset 8: same
                        # packed u8x4 layout as vattr8u (the format code
                        # selects the signed decode, not the packing).
                        vb_words += [(_S8[0] | (_S8[1] << 8) |
                                      (_S8[2] << 16) | (_S8[3] << 24)),
                                     0, 0, 0]
                    elif is_vattr16sn:
                        # R16G16B16A16_SNORM colour at byte offset 8:
                        # same two-u16-word packing as vattr16u.
                        vb_words += [(_N16[0] | (_N16[1] << 16)),
                                     (_N16[2] | (_N16[3] << 16)),
                                     0, 0]
                    elif is_vattr16f:
                        # R16G16B16A16_SFLOAT colour at byte offset 8:
                        # same two-u16-word packing; each u16 is an fp16
                        # bit pattern.
                        vb_words += [(_F16[0] | (_F16[1] << 16)),
                                     (_F16[2] | (_F16[3] << 16)),
                                     0, 0]
                    elif is_vattrrgb8u:
                        # R8G8B8_UNORM colour at byte offset 8: three
                        # bytes R,G,B; byte 3 is outside f_asz=3 and
                        # unused.
                        vb_words += [(_C8[0] | (_C8[1] << 8) |
                                      (_C8[2] << 16)),
                                     0, 0, 0]
                    elif is_vattrrg8u or is_vattr8u1:
                        # R8G8_UNORM (2 bytes) / R8_UNORM (1 byte) at
                        # offset 8: only the present bytes are packed;
                        # the rest of the word is outside f_asz.
                        vb_words += [(_C8[0] |
                                      ((_C8[1] if len(_C8) > 1 else 0)
                                       << 8)),
                                     0, 0, 0]
                    else:
                        vb_words += [f32b(c) for c in COL]
        VP = (0.0, 0.0, 64.0, 64.0, 0.0, 1.0)
        # scis/scio: sub-rectangle scissor clips TRI — gfx_tri_coverage
        # already honours sc, and vkCmdSetScissor below emits the same
        # rect.  scis clips on extent alone (offset 0,0 -> left half);
        # scio uses a non-zero VkOffset2D (24,16) + extent (24,32) so the
        # offset fields are exercised too -> x[24,48) y[16,48).
        is_sci  = 'scis' in gfx and 'scio' not in gfx
        is_scio = 'scio' in gfx
        # rdiscard: rasterizerDiscardEnable=1 discards every primitive
        # before rasterization -> framebuffer keeps the clear colour
        # everywhere (cov is computed but unused by the oracle).
        is_rdiscard = 'rdiscard' in gfx
        SC = ((32, 32, 1, 1) if is_interlock else (0, 0, 32, 64) if is_sci else
              (24, 16, 24, 32) if is_scio else (0, 0, 64, 64))
        # frontFace = CCW(0) -> the ObjPay word carries front_ccw = 1;
        # cull BACK (2).  Only coverage matters — the FS colour is flat.
        # wline/sline: the effective fp32 lineWidth (5.0 -> f_line_w 5px)
        # the coverage oracle expands into a perpendicular band — dynamic
        # vkCmdSetLineWidth for wline, create-info lineWidth for sline;
        # None keeps the single-pixel path for every non-line session.
        lw_bits = f32b(5.0) if (is_wline or is_sline) else None
        # MSAA: 'msaa' token selects a multisampled colour attachment.
        # msaa4 -> 4x (ns=2); plain 'msaa' -> 2x (ns=1).  The resolved
        # exp_img is the per-pixel box average of the N stored samples
        # (covered->frag colour, uncovered->clear) via msaa_resolve_px.
        # Flat-colour sessions only for now — per-sample interpolation
        # (sampleShading / per-sample varyings) is a later stage.
        is_msaa  = 'msaa' in gfx
        msaa_ns  = 2 if 'msaa4' in gfx else 1
        # 'xclr' token: after EndRenderPass, vkCmdClearColorImage rewrites
        # every sample plane of the MSAA attachment before vkCmdResolveImage
        # averages them — the xfer CLEARI per-sample sweep under test.
        is_xclr  = is_msaa and 'xclr' in gfx
        # 'i2i' token: vkCmdCopyImage copies the MSAA attachment into a
        # second multisampled image (ximg) before the resolve reads it —
        # the xfer I2I per-sample-plane sweep under test.  A full-image
        # 1:1 copy is the identity on every sample plane, so the exp
        # image is unchanged; a plane-0-only RTL copy leaves ximg's
        # other planes at their zero init and the resolve mismatches.
        is_xcpy  = is_msaa and 'i2i' in gfx
        if is_inst:
            # union of the INST_N instance triangles; vs_inst shifts
            # clip-x by 0.4*i-0.6 for gl_InstanceIndex i (firstInstance
            # =0), leaving y/z/w untouched
            cov = set()
            for _ii in range(INST_N):
                _dx = 0.4 * _ii - 0.6
                cov |= gfx_tri_coverage(
                    [(x + _dx, y, z, w) for (x, y, z, w) in TRI],
                    VP, SC, CW, CH, front_ccw=1, cull=2)
        elif is_line:
            # LINE_LIST Bresenham over the two clip endpoints (flat
            # colour from vertex 0 -> fs_vcol constant); wline expands
            # each step into the f_line_w perpendicular band
            cov = gfx_line_coverage(L_CLIP, VP, SC, CW, CH,
                                    line_width=lw_bits)
        elif is_lstrip:
            # LINE_STRIP: p_q steps by 1, so the 3 vertices chain two
            # independent Bresenhams (v0->v1, v1->v2); union their
            # footprints (flat colour per segment start -> fs_vcol)
            cov = set()
            for _i in range(len(L_CLIP) - 1):
                cov |= gfx_line_coverage(
                    [L_CLIP[_i], L_CLIP[_i + 1]], VP, SC, CW, CH,
                    line_width=lw_bits)
        elif is_polyln:
            # POLYGON_MODE_LINE: the le_q edge cursor walks the triangle
            # perimeter v0->v1->v2->v0, each edge an independent S_LN_*
            # Bresenham; union the three edge footprints
            cov = set()
            for _i in range(3):
                cov |= gfx_line_coverage(
                    [TRI[_i], TRI[(_i + 1) % 3]], VP, SC, CW, CH,
                    line_width=lw_bits)
        elif is_polypnt:
            # POLYGON_MODE_POINT: l0_w==l1_w so each vertex is a
            # degenerate point->itself Bresenham = its single pixel;
            # union the three vertex pixels.  lgpnt (largePoints) makes
            # each vertex an LGP_S x LGP_S square read from its own
            # VS-out record slot 9 — mirror g6lc_apu_rast f_pt_lo on the
            # signed 16.8 window coord exactly as the is_lgpt POINT_LIST
            # oracle does, one square per TRI vertex.
            if is_lgpnt:
                LGP_S = 4
                scx, scy, scw, sch = SC
                x_lo, x_hi = max(scx, 0), min(scx + scw, CW)
                y_lo, y_hi = max(scy, 0), min(scy + sch, CH)
                vphw = _f32(_f32(VP[2]) * 0.5)
                vphh = _f32(_f32(VP[3]) * 0.5)
                _fma = getattr(math, 'fma', lambda a, b, c: a * b + c)
                cov = set()
                for _vx, _vy, _vz, _vw in TRI:
                    _rcp = _f32(1.0 / _f32(_vw))
                    _nx = _f32(_f32(_vx) * _rcp)
                    _ny = _f32(_f32(_vy) * _rcp)
                    _sx = _f32(_fma(_f32(_nx + 1.0), vphw, _f32(VP[0])))
                    _sy = _f32(_fma(_f32(_ny + 1.0), vphh, _f32(VP[1])))
                    _wx = _f2i_rne(_f32(_sx * 256.0))
                    _wy = _f2i_rne(_f32(_sy * 256.0))
                    _px0 = (_wx - 128 * LGP_S + 128) >> 8
                    _py0 = (_wy - 128 * LGP_S + 128) >> 8
                    for _px in range(_px0, _px0 + LGP_S):
                        if not (x_lo <= _px < x_hi):
                            continue
                        for _py in range(_py0, _py0 + LGP_S):
                            if y_lo <= _py < y_hi:
                                cov.add((_px, _py))
            else:
                cov = set()
                for _i in range(3):
                    cov |= gfx_line_coverage(
                        [TRI[_i], TRI[_i]], VP, SC, CW, CH)
        else:
            cov = gfx_tri_coverage(
                DCLAMP_CLIP if is_dclamplike else
                PERSP_CLIP if is_persp else
                DERIV_POS if is_deriv or is_deriv2 or is_demdrv else TRI,
                VP, SC, CW, CH, front_ccw=1, cull=2)
        # MSAA per-sample coverage: mcov[(px,py)] = bit s covered, built
        # with the same vertex selection as cov.  cov becomes the
        # any-sample-covered set so the depth/stencil/kill consumers
        # below see the MSAA footprint; exp_img resolves per sample.
        mcov = {}
        if is_msaa:
            if is_line or is_lstrip or is_polyln or is_polypnt:
                # line / polygon-mode-line / polygon-mode-point primitives:
                # the rasterizer marks every line/point fragment
                # fs_msaa_q=4'hF (a covered pixel writes all its samples —
                # exact for the pixel-aligned point squares, a conservative
                # full-coverage approximation for the thin line band).
                # Mirror that with a full per-sample mask on each cov pixel
                # so the resolve and the per-sample ROP agree; diamond-exit
                # per-sample line coverage is a later refinement.
                _fm = (1 << (1 << msaa_ns)) - 1
                mcov = {px: _fm for px in cov}
            elif is_inst:
                # instanced draw: cov unions INST_N clip-x-shifted triangles;
                # mirror with the same per-instance shift, OR-ing the sample
                # masks (a sample is covered when ANY instance covers it —
                # flat frag colour makes the resolve colour-invariant).
                mcov = {}
                for _ii in range(INST_N):
                    _dx = 0.4 * _ii - 0.6
                    _im = gfx_msaa_coverage(
                        [(x + _dx, y, z, w) for (x, y, z, w) in TRI],
                        VP, SC, CW, CH, 1, 2, msaa_ns)
                    for _pk, _mk in _im.items():
                        mcov[_pk] = mcov.get(_pk, 0) | _mk
            else:
                _mv = (DCLAMP_CLIP if is_dclamplike else
                       PERSP_CLIP if is_persp else
                       DERIV_POS if is_deriv or is_deriv2 or is_demdrv else TRI)
                mcov = gfx_msaa_coverage(_mv, VP, SC, CW, CH, 1, 2, msaa_ns)
            cov = set(mcov)
        # §multi-draw-indirect Count: an effective draw count of zero
        # (stored count clamped by maxDrawCount) retires the record with
        # no draw work in cmdexec — the coverage oracle must likewise
        # emit an empty footprint so the readback stays at the clear
        # colour.  Count>0 unions the stride-stepped commands, which are
        # identical triangles here so the single-triangle cov already
        # matches.
        if (is_dcnt or is_ixcnt) and min(_ccount, _cmax) == 0:
            cov = set()
        if is_blend:
            # clear (0.2,0.2,0.2,1); out = src*0.75 + dst*0.25 ->
            # r=0.8->204, g=b=0.05->13, a=0.8125->207 (all off the
            # UNORM rounding boundary); R|G<<8|B<<16|A<<24
            tri_w = (204 | (13 << 8) | (13 << 16) | (207 << 24))
            clr_w = 0xFF33_3333
        elif is_lop:
            if is_srgb:
                # sRGB + logicOp: the logic op is NOT applied (lop_on_w
                # gates on !f_is_srgb) and logicOpEnable disables
                # blending — covered px hold the plain encoded source
                # colour, uncovered px the encoded clear.
                _cb = [_enc8(c, _d)
                       for c, _d in enumerate((0.2, 0.4, 0.6, 1.0))]
                clr_w = (_cb[0] | (_cb[1] << 8) | (_cb[2] << 16) |
                         (_cb[3] << 24))
                _rb = [_enc8(c, _d) for c, _d in enumerate(COL)]
                tri_w = (_rb[0] | (_rb[1] << 8) | (_rb[2] << 16) |
                         (_rb[3] << 24))
            else:
                # logicOp: per-channel f_lop(lop_op, src, dst) on the
                # UNORM8 encodings of the constant src COL and the clear
                # dst (0.2,0.4,0.6,1.0); uncovered px keep the clear word.
                # The 16-case table mirrors rast.sv f_lop (VkLogicOp
                # CLEAR..SET).
                def _lop(s, d):
                    return ((0x00, s & d, s & (~d & 0xFF), s,
                             (~s & 0xFF) & d, d, s ^ d, s | d,
                             (~(s | d)) & 0xFF, (~(s ^ d)) & 0xFF,
                             (~d) & 0xFF, s | (~d & 0xFF), (~s) & 0xFF,
                             ((~s) & 0xFF) | d, (~(s & d)) & 0xFF,
                             0xFF)[lop_op])
                _sb = [cl_f32_u8(f32b(c)) for c in COL]
                _db = [cl_f32_u8(f32b(c)) for c in (0.2, 0.4, 0.6, 1.0)]
                _rb = [_lop(_sb[i], _db[i]) for i in range(4)]
                tri_w = (_rb[0] | (_rb[1] << 8) | (_rb[2] << 16) |
                         (_rb[3] << 24))
                clr_w = (_db[0] | (_db[1] << 8) | (_db[2] << 16) |
                         (_db[3] << 24))
        elif is_bop or is_bfac:
            # blendOp/blendFactor: dst operand = UNORM8 roundtrip of the
            # clear (u8 then f32(u8)*K, K=0x3B808081).  Only clr_w is
            # needed here — the covered word is per-pixel in exp_img.
            # On an sRGB attachment the clear stores sRGB-encoded RGB
            # (_enc8) instead of plain UNORM8.  On raw32 the stored word
            # is clear_color[0] raw — the is_bop clear's channel 0 = 0.25.
            if is_r32f or is_r32u:
                clr_w = f32b(0.25)
            else:
                _cb = [_enc8(c, _d)
                       for c, _d in enumerate((0.25, 0.5, 0.125, 0.375))]
                clr_w = (_cb[0] | (_cb[1] << 8) | (_cb[2] << 16) |
                         (_cb[3] << 24))
            tri_w = clr_w
        elif is_tex:
            # 1x1 texture texel RGBA8 = (200,80,160,255); the FS emits
            # the sampled colour -> framebuffer (200,80,160,255)
            tri_w = (200 | (80 << 8) | (160 << 16) | (255 << 24))
            clr_w = 0xFF00_0000
        else:
            tri_w = (51 | (102 << 8) | (153 << 16) | (255 << 24))
            clr_w = 0xFF00_0000          # clear (0,0,0,1) RGBA8
        PTS_N = 0
        if is_pts:
            # byte pairs (x, y): one point per vertex; the vertex shader
            # maps v/255 -> 1.998 v/255 - 0.999 and a 1-px point covers
            # the pixel whose centre lies in [fb - .5, fb + .5), i.e.
            # floor(fb).  Values keep fb >= 0.1 px from a pixel edge so
            # the oracle is rounding-convention independent.
            def fbpix(v):
                fb = ((1.998 * v / 255.0 - 0.999) + 1.0) * 0.5 * CW
                # clearance from a pixel edge; vidx's fixed grid keeps
                # >= 0.02 px, still 5x the raster's 1/256-px precision
                assert abs(fb - round(fb)) >= (0.01 if is_vidx else 0.1), v
                return int(fb // 1)
            def edge_ok(c):
                fb = ((1.998 * c / 255.0 - 0.999) + 1.0) * 0.5 * CW
                return abs(fb - round(fb)) >= 0.1
            PTS = []
            if is_vidx:
                # pos = (i % 256, i / 256) / 255: 256 vertices = one row
                # (y fb 0.032 -> pixel row 0), all x edge-safe
                PTS = [(i % 256, i // 256) for i in range(256)]
            elif 'ptsrg8x' in gfx:
                # CTS per-draw vertex count: 512 points (1024-byte buffer
                # at stride 2), seeded LCG positions; overlaps are fine
                # — the oracle is the union of covered pixels
                s = 0x1234
                while len(PTS) < 512:
                    s = (s * 1103515245 + 12345) & 0x7FFFFFFF
                    v, u = (s >> 8) & 0xFF, (s >> 16) & 0xFF
                    if edge_ok(v) and edge_ok(u):
                        PTS.append((v, u))
            else:
                for v in range(3, 256, 9):
                    u = (v * 7 + 11) % 256
                    if edge_ok(v) and edge_ok(u):
                        PTS.append((v, u))
            PTS_N = len(PTS)
            # vidx: the points come from gl_VertexIndex — the RG8 bytes
            # below only fill the (unused, still bound) vertex buffer
            pb = bytes(b & 0xFF for p in PTS for b in p)
            pb += bytes((-len(pb)) % 4)
            vb_words = [w[0] for w in struct.iter_unpack('<I', pb)]
            if is_lgpt:
                # lgpt largePoints: each vertex rasterizes as an
                # LGP_S x LGP_S square (gl_PointSize = LGP_S in
                # vs_cts_lgpt.spv).  Mirror g6lc_apu_rast f_pt_lo on the
                # signed 16.8 window coord: the square's top-left pixel
                # is floor((v - 128*s + 128)/256) and it covers the next
                # s-1 pixels on each axis.  fb is the analytic window
                # coord (== the viewport sx for VP=(0,0,CW,CH)); quantize
                # to the same 16.8 fixed point the raster transform emits.
                LGP_S = 4
                scx, scy, scw, sch = SC
                x_lo, x_hi = max(scx, 0), min(scx + scw, CW)
                y_lo, y_hi = max(scy, 0), min(scy + sch, CH)
                cov = set()
                for vx_b, vy_b in PTS:
                    fbx = _f32(((1.998 * vx_b / 255.0 - 0.999) + 1.0)
                               * 0.5 * CW)
                    fby = _f32(((1.998 * vy_b / 255.0 - 0.999) + 1.0)
                               * 0.5 * CH)
                    wx = _f2i_rne(_f32(fbx * 256.0))
                    wy = _f2i_rne(_f32(fby * 256.0))
                    px0 = (wx - 128 * LGP_S + 128) >> 8
                    py0 = (wy - 128 * LGP_S + 128) >> 8
                    for px in range(px0, px0 + LGP_S):
                        if not (x_lo <= px < x_hi):
                            continue
                        for py in range(py0, py0 + LGP_S):
                            if y_lo <= py < y_hi:
                                cov.add((px, py))
            else:
                cov = {(fbpix(x), fbpix(y)) for x, y in PTS}
            if is_msaa:
                # POINT_LIST MSAA: the rasterizer marks every point
                # fragment fs_msaa_q=4'hF (ln_q) — a covered pixel writes
                # all its samples (exact for the pixel-aligned point
                # squares).  cov is only final here (PTS-derived), so the
                # full-mask mcov is built now, overwriting the temporary
                # triangle mcov from above.
                _fm = (1 << (1 << msaa_ns)) - 1
                mcov = {px: _fm for px in cov}
            tri_w = 0xFFFF_FFFF                       # white RGBA8
            note('%s: %d points, %d px covered'
                 % ('lgpt' if is_lgpt else 'ptsrg8', PTS_N, len(cov)))
        if is_fsubo:
            tri_w = 0xFF00FF00            # UBO colour (0,1,0,1) as RGBA8
        if is_interlock:
            assert cov == {(32, 32)}
            tri_w = 0xff00ff87            # last token: round(255 * 17/32)
        # fs_kill discards on ((x>>3)+(y>>3))&1 over FragCoord == the
        # framebuffer pixel (px,py); killed lanes write no colour so
        # they keep clr_w.  FragCoord int coords == (w%CW, w//CW).
        # out_w is the covered-pixel colour: tri_w except gather, whose
        # OpImageGather result is a fixed function of the texel —
        # g0=(R,R,R,R)=(200,)*4 via comp0, g1=(G,)*4=(80,)*4 via comp1,
        # o=vec4(g0.x,g0.w,g1.x,g1.z)=(200,200,80,80) on the 1x1 CIS.
        # killfn survivors: other()=vcol*2=(0.4,0.8,1.2,2.0) then
        # +vec4(0,0,0.25,0)=(0.4,0.8,1.45,2.0), clamped to UNORM ->
        # (102,204,255,255) = R|G<<8|B<<16|A<<24.
        # fncall: l2->l3->shade chain + dark(inout,0.5) + early() on
        # constant vcol=(0.2,0.4,0.6,1.0) -> (0.08,0.305,0.68,1.51) ->
        # UNORM (20,78,173,255) = 0xFFAD4E14.
        # dpair: covered colour is near-red (0xFF0000FF) when the near
        # tri wins (dtest LESS, dgtoff control) else far-blue
        # (0xFFFF0000); the *_off twins flip the winner by disabling
        # the test so the last-drawn tri overwrites.
        out_w = (0xFF0000FF if dp_red_wins else 0xFFFF0000) \
            if is_dpair else \
            (200 | (200 << 8) | (80 << 16) | (80 << 24)) \
            if is_ftexg else \
            (0x66 | (0xCC << 8) | (0xFF << 16) | (0xFF << 24)) \
            if is_killfn else \
            0xFFAD4E14 if is_fncall else tri_w
        # kill masks: fs_kill drops the FragCoord 8x8 checkerboard;
        # fs_kill_fn drops odd-x lanes (int(FragCoord.x)&1==1 -> killer).
        # Both map int(FragCoord) == the framebuffer pixel (px,py).
        exp_img2 = []                     # mrt attachment-1 expected image
        exp_img3 = []                     # mrt3 attachment-2 expected image
        exp_img4 = []                     # mrt4 attachment-3 expected image
        exp_img5 = []                     # mrt8 attachment-4 expected image
        exp_img6 = []                     # mrt8 attachment-5 expected image
        exp_img7 = []                     # mrt8 attachment-6 expected image
        exp_img8 = []                     # mrt8 attachment-7 expected image
        if is_deriv:
            # quad-lane derivative oracle over the fullscreen gradient:
            # per-pixel bit-exact vcol neighbours -> dFdx/dFdy/fwidth
            # (coarse + fine) -> fs_deriv expression -> packed word.
            _gp = gfx_deriv_pixels(DERIV_POS, DERIV_COLS, VP, SC, CW, CH,
                                   1, 2)
            exp_img = [_gp.get((w % CW, w // CW), clr_w)
                       for w in range(CW * CH)]
        elif is_deriv2:
            # two-varying coarse-derivative oracle: vuv (uv attr) and vc
            # (c attr) interpolated over the fullscreen tri, then
            # fwidth(vuv)*8 / dFdx(vc.r)*4+0.5 -> packed word.
            _gp = gfx_deriv2_pixels(DERIV_POS, DERIV2_UV, DERIV2_C,
                                     VP, SC, CW, CH, 1, 2)
            exp_img = [_gp.get((w % CW, w // CW), clr_w)
                       for w in range(CW * CH)]
        elif is_demdrv:
            # demote-derivative oracle: odd-x lanes are helpers (no
            # write -> clr_w) but feed dFdxFine; even-x lanes emit
            # (dFdxFine(v), v, vcol.g, 1).
            _gp = gfx_demdrv_pixels(DERIV_POS, DERIV_COLS, VP, SC, CW, CH,
                                    1, 2)
            exp_img = [_gp.get((w % CW, w // CW), clr_w)
                       for w in range(CW * CH)]
        elif is_persp:
            # perspective-correct interpolation: vs_clip gives clip w=-z
            # varying per vertex; gfx_grad_pixels does the full
            # x/w,y/w divide + vrw=1/w + pv=lam*rcpa*vrw + rs=1/sum.
            if is_msaa:
                # MSAA resolve: the frag colour is the centre-
                # interpolated vcol evaluated at EVERY mcov-covered
                # pixel's centre (frag*256+128).  gfx_interp_map has no
                # coverage early-out, so centre-outside pixels that still
                # own covered samples get the same extrapolated value the
                # RTL interpolates; uncovered samples hold clr_w and
                # msaa_resolve_px box-averages.  Culling needs no check
                # here — a culled triangle yields empty mcov -> all clr_w.
                _gm = gfx_interp_map(PERSP_CLIP, GRAD_COLS, VP, SC,
                                     list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _fv = _gm.get((_px, _py))
                    _fw = _u8pack(_fv) if _fv is not None else clr_w
                    if is_a2c and _fv is not None:
                        # frag alpha = interpolated vcol.a = _fv[3]
                        _mk &= _a2c_mask(_fv[3], _ns)
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(PERSP_CLIP, GRAD_COLS, VP, SC, CW, CH,
                                      1, 2)
                exp_img = [_u8pack(_gp[(w % CW, w // CW)])
                           if (w % CW, w // CW) in _gp else clr_w
                           for w in range(CW * CH)]
        elif is_bop:
            # blendOp ONE/ONE per pixel.  dst operand = the UNORM8
            # roundtrip: clear quantized to u8 then dequantized as
            # f32(u8)*K, K=0x3B808081 (~1/255) — NOT the f32 clear.
            # src = bit-exact interpolated vcol (gfx_grad_pixels).  RTL
            # sequence: bm1=src*1.0, bm2=dst*1.0, then ADD(b+c)/SUB(b-c)
            # /RSUB(d-s); MIN/MAX (op>=3) skip factors, f32 compare.
            _dst = (0.25, 0.5, 0.125, 0.375)
            _K255 = struct.unpack('<f', struct.pack('<I', 0x3B808081))[0]
            if is_srgb:
                # sRGB dst operand: the stored clear byte is sRGB-encoded
                # (_enc8); RGB decodes TO_LIN16*K16 (K16=0x37800080,
                # *1/65535), alpha stays UNORM8*K255.
                _K16 = _f32(struct.unpack('<f',
                                          struct.pack('<I', 0x37800080))[0])
                _sdb = [_enc8(c, _dst[c]) for c in range(4)]
                _df = [_f32(float(srgb_lut.TO_LIN16[_sdb[c]]) * _K16)
                       if c < 3 else _f32(_sdb[c] * _K255)
                       for c in range(4)]
            else:
                _df = [_f32(cl_f32_u8(f32b(_dst[c])) * _K255)
                       for c in range(4)]
            _gp = gfx_grad_pixels(TRI, [COL] * 3, VP, SC, CW, CH, 1, 2)
            def _bopv(s, d):
                return (_f32(s + d) if bop_op == 0 else
                        _f32(s - d) if bop_op == 1 else
                        _f32(d - s) if bop_op == 2 else
                        (s if s < d else d) if bop_op == 3 else
                        (s if d < s else d))
            exp_img = []
            # rgba16f stores four fp16 channels per 8 B pixel; the
            # readback gate emits two 32-bit words per pixel.  exp_img
            # therefore holds one 64-bit value per pixel on this path:
            # {A16,B16,G16,R16} with the low word {G,R} first in memory.
            _clr64 = None
            if is_rgba16f:
                _hc = [cl_f32_f16(f32b(_d))
                       for _d in (0.25, 0.5, 0.125, 0.375)]
                _clr64 = ((_hc[3] << 48) | (_hc[2] << 32) |
                          (_hc[1] << 16) | _hc[0])
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                _v = _gp.get((_px, _py))
                if _v is None:
                    exp_img.append(_clr64 if is_rgba16f else clr_w)
                elif is_r32f or is_r32u:
                    # raw32 (is_bloff only): the stored pixel is res_q[0]
                    # = the interpolated channel-0 f32 written raw — no
                    # UNORM encode, no clamp, channels 1..3 ignored.  On
                    # r32u the FS bitcasts vcol.r to uint, so the stored
                    # bits are the same f32b(_v[0]) word.
                    exp_img.append(f32b(_v[0]))
                elif is_rgba16f:
                    # rgba16f (is_bloff only): f32->f16 per channel, RNE,
                    # saturate to inf — the same conversion the raster
                    # f_f32_f16 performs.  No UNORM scale, no clamp.
                    _h = [cl_f32_f16(f32b(_v[c])) for c in range(4)]
                    exp_img.append((_h[3] << 48) | (_h[2] << 32) |
                                   (_h[1] << 16) | _h[0])
                else:
                    # is_gpush: fs_push emits o.rgb = vcol.rgb + pc.rgb,
                    # o.a = 1.0 (pc = the vkCmdPushConstants vec4
                    # (0.1,0.2,0.3,1.0), only .rgb consumed).  Model the
                    # fp32 add exactly: fp32(vcol)+fp32(pc) correctly-
                    # rounded, then _enc8 store-encodes; alpha is the
                    # forced 1.0, not vcol.a.  Checked before is_bloff
                    # (is_bloff forces is_bop, so gpush rides that branch).
                    _PC = (0.1, 0.2, 0.3)
                    _rb = ([(_enc8(c, _f32(_v[c] + _f32(_PC[c])))
                             if c < 3 else _enc8(3, 1.0))
                            for c in range(4)]
                           if is_gpush else
                           # alphaToOne replaces the post-blend alpha with
                           # 1.0 at writeback (rast rop_b3); blend is off on
                           # the bloff base so _v is already post-blend.
                           [_enc8(c, 1.0 if (is_a2o and c == 3) else _v[c])
                            for c in range(4)]
                           if is_bloff else
                           [_enc8(c, _bopv(_v[c], _df[c]))
                            for c in range(4)])
                    if is_cwm:
                        # colourWriteMask: channels whose mask bit is clear
                        # keep the dst (clear) byte instead of the blend.
                        _rb = [_rb[c] if (cwm_mask >> c) & 1
                               else (clr_w >> (8 * c)) & 0xFF
                               for c in range(4)]
                    exp_img.append(_rb[0] | (_rb[1] << 8) |
                                   (_rb[2] << 16) | (_rb[3] << 24))
        elif is_bfac:
            # blendFactor ADD: sf/df operand values via f_fbase mirror
            # (src/dst colour/alpha per component, constants unused),
            # bm1=src*sf, bm2=dst*df (MUL), result=bm1+bm2.  dst is the
            # UNORM8 roundtrip; src is bit-exact interpolated vcol.
            _dst = (0.25, 0.5, 0.125, 0.375)
            _K255 = struct.unpack('<f', struct.pack('<I', 0x3B808081))[0]
            _df = [_f32(cl_f32_u8(f32b(_dst[c])) * _K255)
                   for c in range(4)]
            _gp = gfx_grad_pixels(TRI, [COL] * 3, VP, SC, CW, CH, 1, 2)
            _sfc, _dfc, _sfa, _dfa = bfac
            def _fbv(f, c, sv, dv):
                if f == 0:
                    b = 0.0
                elif f == 1:
                    b = 1.0
                elif f in (2, 3):
                    b = sv[c]
                elif f in (4, 5):
                    b = dv[c]
                elif f in (6, 7):
                    b = sv[3]
                elif f in (8, 9):
                    b = dv[3]
                elif f == 10:
                    # SRC_ALPHA_SATURATE: colour channels only —
                    # min(src_alpha, 1 - dst_alpha); never an alpha factor.
                    b = 1.0 if c == 3 else min(sv[3], _f32(1.0 - dv[3]))
                else:
                    # f in 11..14: CONSTANT_COLOR/A and 1M_ variants read
                    # blendConstants[c] (c==3 -> the alpha constant).
                    b = _f32(_BLC[c])
                return _f32(1.0 - b) if f in (3, 5, 7, 9, 12, 14) else b
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                _v = _gp.get((_px, _py))
                if _v is None:
                    exp_img.append(clr_w)
                else:
                    _rb = []
                    for c in range(4):
                        # channels 0..2 blend with the colour factors,
                        # channel 3 (alpha) with the alpha factors.
                        _sf = _sfc if c < 3 else _sfa
                        _dfac = _dfc if c < 3 else _dfa
                        _sfv = _fbv(_sf, c, _v, _df)
                        _dfv = _fbv(_dfac, c, _v, _df)
                        _bm1 = _f32(_v[c] * _sfv)
                        _bm2 = _f32(_df[c] * _dfv)
                        _rb.append(cl_f32_u8(f32b(_f32(_bm1 + _bm2))))
                    exp_img.append(_rb[0] | (_rb[1] << 8) |
                                   (_rb[2] << 16) | (_rb[3] << 24))
        elif is_grad or is_fcolor or is_mrt:
            # smooth-varying interpolation: per-pixel bit-exact fpnew
            # oracle -> interpolated f32 vcol vec4; pack per the FS.
            _gp = gfx_grad_pixels(TRI, GRAD_COLS, VP, SC, CW, CH, 1, 2)
            exp_img = []
            if is_mrtblend:
                # att1 blend dst = its OWN clear (0,0,1,1) -> UNORM8
                # (0,0,255,255) -> dequantized f32 via the u8*K255
                # roundtrip (K255=0x3B808081 ~1/255), same as is_bfac.
                _K255 = struct.unpack('<f', struct.pack('<I', 0x3B808081))[0]
                _df1 = [_f32(cl_f32_u8(f32b(0.0 if c < 2 else 1.0))
                            * _K255) for c in range(4)]
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                _v = _gp.get((_px, _py))
                if _v is None:
                    exp_img.append(clr_w)
                    if is_mrt:
                        # att1 has its OWN clear (0,0,1,1)->0xFFFF0000 —
                        # uncovered att1 px take it, NOT the att0 clr_w.
                        # Verifies cmdexec's per-attachment clearv_q[att*4]
                        # indexing (identical clears would leave it dark).
                        exp_img2.append(0xFFFF0000)
                        if is_mrt3:
                            # att2 has its OWN clear (0,1,0,1)->0xFF00FF00.
                            exp_img3.append(0xFF00FF00)
                            if is_mrt4:
                                # att3 has its OWN clear (1,1,0,1)
                                # ->0xFF00FFFF.
                                exp_img4.append(0xFF00FFFF)
                                if is_mrt8:
                                    # att4..7 each have their OWN clear:
                                    # (1,0,0,1)->0xFF0000FF (0,1,1,1)->0xFFFFFF00
                                    # (1,0,1,1)->0xFFFF00FF (1,1,1,1)->0xFFFFFFFF
                                    exp_img5.append(0xFF0000FF)
                                    exp_img6.append(0xFFFFFF00)
                                    exp_img7.append(0xFFFF00FF)
                                    exp_img8.append(0xFFFFFFFF)
                elif is_fcolor or is_mrt:
                    # fs_color/fs_mrt o0: o = vcol*0.5 + splat(
                    # FragCoord.x*0.001); fragx = px+0.5.  VectorTimesScalar
                    # /FMUL/FAdd f32.  (fs_mrt o0 is the identical expr.)
                    _fx = _f32((_px + 0.5) * _f32(0.001))
                    _cv = tuple(_f32(_f32(_v[c] * 0.5) + _fx)
                                for c in range(4))
                    _w0 = _u8pack(_cv)
                    if is_mrtlop:
                        # logicOp XOR (VkLogicOp 6) on EVERY attachment:
                        # per-channel s^d on the UNORM8 src bytes vs the
                        # attachment's OWN clear dst.  att0 src=_w0 bytes,
                        # dst=att0 clear (0,0,0,1)->[0,0,0,255].
                        _b0 = [_w0 & 0xFF, (_w0 >> 8) & 0xFF,
                               (_w0 >> 16) & 0xFF, (_w0 >> 24) & 0xFF]
                        _d0 = [0, 0, 0, 255]
                        _r0 = [_b0[c] ^ _d0[c] for c in range(4)]
                        exp_img.append(_r0[0] | (_r0[1] << 8)
                                       | (_r0[2] << 16)
                                       | (_r0[3] << 24))
                    else:
                        exp_img.append(_w0)
                    if is_mrt:
                        if is_mrtblend:
                            # att1: o1 = vec4(c.b,c.g,c.r,c.a) = permute
                            # of the fp32 _cv, then per-attachment BLEND
                            # SRC_ALPHA(6)/1-SRC_ALPHA(7) ADD vs the att1
                            # clear dst _df1 — dr_q.blend[1] path.
                            # bm1=src*sf, bm2=dst*df, ADD -> u8 (is_bfac
                            # order).  src_alpha = o1.w = _cv[3].
                            _o1 = (_cv[2], _cv[1], _cv[0], _cv[3])
                            _sa = _o1[3]
                            _dfac = _f32(1.0 - _sa)
                            _rb = []
                            for c in range(4):
                                _bm1 = _f32(_o1[c] * _sa)
                                _bm2 = _f32(_df1[c] * _dfac)
                                _rb.append(cl_f32_u8(f32b(_f32(_bm1 + _bm2))))
                            exp_img2.append(_rb[0] | (_rb[1] << 8)
                                            | (_rb[2] << 16)
                                            | (_rb[3] << 24))
                        elif is_mrtlop:
                            # att1: o1 permute bytes [b2,b1,b0,b3] then
                            # logicOp XOR vs att1's OWN clear dst
                            # (0,0,1,1)->[0,0,255,255]: per-channel s^d.
                            #   R: b2^0=b2  G: b1^0=b1
                            #   B: b0^255=~b0  A: b3^255=~b3
                            _p1 = [((_w0 >> 16) & 0xFF),
                                   ((_w0 >> 8) & 0xFF),
                                   (_w0 & 0xFF),
                                   ((_w0 >> 24) & 0xFF)]
                            _d1 = [0, 0, 255, 255]
                            _r1 = [_p1[c] ^ _d1[c] for c in range(4)]
                            exp_img2.append(_r1[0] | (_r1[1] << 8)
                                            | (_r1[2] << 16)
                                            | (_r1[3] << 24))
                        else:
                            # fs_mrt o1 = vec4(c.b,c.g,c.r,c.a): pure R<->B
                            # channel permutation in fp32 BEFORE the
                            # per-channel UNORM8 encode -> commutes ->
                            # att1's covered word is att0's R/B swapped.
                            exp_img2.append(
                                (((_w0 >> 16) & 0xFF)
                                 | (((_w0 >> 8) & 0xFF) << 8)
                                 | ((_w0 & 0xFF) << 16)
                                 | (_w0 & 0xFF000000)))
                        if is_mrt3:
                            # fs_mrt3 o2 = vec4(c.g,c.b,c.r,c.a): RGB
                            # left-rotation -> bytes [G,B,R,A]=[b1,b2,b0,b3],
                            # a DIFFERENT permutation than o1's [b2,b1,b0,b3]
                            # so att2 is independently observable.
                            _pw2 = (((_w0 >> 8) & 0xFF)
                                    | (((_w0 >> 16) & 0xFF) << 8)
                                    | ((_w0 & 0xFF) << 16)
                                    | (_w0 & 0xFF000000))
                            if is_mrtlop:
                                # att2 logicOp XOR vs its OWN clear
                                # (0,1,0,1)->u8 [0,255,0,255]: per-byte s^d.
                                _cb2 = [0, 255, 0, 255]
                                _pw2 = (_lopw(_pw2, _cb2))
                            exp_img3.append(_pw2)
                            if is_mrt4:
                                # fs_mrt4 o3 = vec4(c.a,c.b,c.g,c.r): FULL
                                # channel reversal -> bytes [A,B,G,R]=
                                # [b3,b2,b1,b0], the most distinct
                                # permutation so att3 is observable.
                                _pw3 = (((_w0 >> 24) & 0xFF)
                                        | (((_w0 >> 16) & 0xFF) << 8)
                                        | (((_w0 >> 8) & 0xFF) << 16)
                                        | ((_w0 & 0xFF) << 24))
                                if is_mrtlop:
                                    # att3 logicOp XOR vs its OWN clear
                                    # (1,1,0,1)->u8 [255,255,0,255].
                                    _cb3 = [255, 255, 0, 255]
                                    _pw3 = (_lopw(_pw3, _cb3))
                                exp_img4.append(_pw3)
                                if is_mrt8:
                                    # fs_mrt8 o4..o7 -> attachments 4..7:
                                    # further distinct channel permutations
                                    # of the same base colour c (packed byte
                                    # indices into _w0 are [R,G,B,A]=[0,1,2,3]):
                                    #   o4=(c.r,c.b,c.g,c.a)->[0,2,1,3] att4
                                    #   o5=(c.g,c.r,c.b,c.a)->[1,0,2,3] att5
                                    #   o6=(c.b,c.a,c.g,c.r)->[2,3,1,0] att6
                                    #   o7=(c.a,c.r,c.g,c.b)->[3,0,1,2] att7
                                    # is_mrtlop: logicOp XOR vs each att's OWN
                                    # clear — the same _lopw per-byte s^d path
                                    # att0..3 use (att4-7 clears are the is_mrt8
                                    # distinct (r,g,b,1) tuples).
                                    exp_img5.append(
                                        _lopw(_bperm(_w0, (0, 2, 1, 3)),
                                              [255, 0, 0, 255])
                                        if is_mrtlop else
                                        _bperm(_w0, (0, 2, 1, 3)))
                                    exp_img6.append(
                                        _lopw(_bperm(_w0, (1, 0, 2, 3)),
                                              [0, 255, 255, 255])
                                        if is_mrtlop else
                                        _bperm(_w0, (1, 0, 2, 3)))
                                    exp_img7.append(
                                        _lopw(_bperm(_w0, (2, 3, 1, 0)),
                                              [255, 0, 255, 255])
                                        if is_mrtlop else
                                        _bperm(_w0, (2, 3, 1, 0)))
                                    exp_img8.append(
                                        _lopw(_bperm(_w0, (3, 0, 1, 2)),
                                              [255, 255, 255, 255])
                                        if is_mrtlop else
                                        _bperm(_w0, (3, 0, 1, 2)))
                else:
                    exp_img.append(_u8pack(_v))
        elif is_dne or is_dnever:
            # NOTEQUAL/NEVER test-on rejects every fragment (NOTEQUAL:
            # both tris sit at z==clear; NEVER: unconditional) ->
            # framebuffer keeps the clear colour everywhere.
            exp_img = [clr_w for _ in range(CW * CH)]
        elif is_rdiscard:
            # rasterizerDiscardEnable discards every primitive before
            # rasterization -> no fragments -> clear colour everywhere.
            exp_img = [clr_w for _ in range(CW * CH)]
        elif is_dclampoff:
            # depthClampEnable=0: the z>w triangle is near/far-clipped
            # -> no fragments -> clear colour everywhere.  (is_dclamp
            # falls through to the cov->out_w base branch: unclipped.)
            exp_img = [clr_w for _ in range(CW * CH)]
        elif is_ftexn:
            # NEAREST multi-texel: interpolate vcol.xy (=uv attr, w=1 so
            # the perspective divisor is exact) bit-exact per covered px,
            # then the W_TX* NEAREST transform — floor(u*w)/floor(v*h)
            # in f32 (f2i RDN) + CLAMP_TO_EDGE to [0,dim-1] — fetches one
            # RGBA8 texel; UNORM8 writeback is the identity so the packed
            # word is the texel bytes verbatim.
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            def _ftexn_fw(_v):
                _iu = int(_f32(_v[0] * TEX_W))
                _iv = int(_f32(_v[1] * TEX_H))
                _iu = 0 if _iu < 0 else (TEX_W - 1 if _iu >= TEX_W
                                         else _iu)
                _iv = 0 if _iv < 0 else (TEX_H - 1 if _iv >= TEX_H
                                         else _iv)
                return TEX_TEXELS[_iv * TEX_W + _iu]
            if is_msaa:
                # MSAA resolve: uv interpolated at every mcov-covered
                # pixel's centre (centre-outside pixels extrapolate,
                # matching RTL pixel-centre interp), NEAREST fetch, then
                # covered->frag / uncovered->clr_w box-average.
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexn_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexn_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexl:
            # LINEAR bilinear (W_TX*): 8.8 coord su=floor(u*w*256-128)
            # gives texel index su>>8 + 8-bit fraction su&0xFF; four
            # CLAMP_TO_EDGE corners weighted wu*wv (sum 65536) each add
            # gw*ch (ch=texel byte*0x101 u16) to acc; rr=(acc+0x8000)>>16
            # normalises to u16, wb=rr*0x37800080 f32 -> UNORM8.  Mirrors
            # spirv_model img_op lin path + tx_finish_pts UNORM arm.
            _K = struct.unpack('<f', struct.pack('<I', 0x37800080))[0]
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            def _ftexl_fw(_v):
                _su = int(math.floor(_f32(_v[0] * TEX_W * 256 - 128)))
                _sv = int(math.floor(_f32(_v[1] * TEX_H * 256 - 128)))
                _iu, _fu = _su >> 8, _su & 0xFF
                _iv, _fv = _sv >> 8, _sv & 0xFF
                _acc = [0, 0, 0, 0]
                for _du, _dv, _wu, _wv in (
                        (_iu, _iv, 256 - _fu, 256 - _fv),
                        (_iu + 1, _iv, _fu, 256 - _fv),
                        (_iu, _iv + 1, 256 - _fu, _fv),
                        (_iu + 1, _iv + 1, _fu, _fv)):
                    _cu = 0 if _du < 0 else (TEX_W - 1 if _du >= TEX_W
                                             else _du)
                    _cv = 0 if _dv < 0 else (TEX_H - 1 if _dv >= TEX_H
                                             else _dv)
                    _tw = TEX_TEXELS[_cv * TEX_W + _cu]
                    _gw = _wu * _wv
                    for _c in range(4):
                        _tb = (_tw >> (8 * _c)) & 0xFF
                        # sRGB (ftexls): RGB decode via TO_LIN16 before the
                        # weight accumulate; alpha stays UNORM *0x101.
                        _ch = (srgb_lut.TO_LIN16[_tb]
                               if (_c < 3 and is_ftexls) else _tb * 0x101)
                        _acc[_c] += _gw * _ch
                _wb = []
                for _c in range(4):
                    _rr = (0xFFFF if _acc[_c] + 0x8000 >= 0x100000000
                           else (_acc[_c] + 0x8000) >> 16)
                    _wb.append(_f32(float(_rr) * _K))
                return _u8pack(_wb)
            if is_msaa:
                # MSAA resolve: uv at every mcov-covered pixel centre
                # (centre-outside extrapolates), bilinear fetch once per
                # pixel, covered->frag / uncovered->clr_w box-average.
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexl_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexl_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexr:
            # NEAREST + REPEAT (W_TX* f_twrap m=0): same floor(u*w)
            # integer coord as ftexn but the coord wraps mod dim instead
            # of clamping.  uv spans beyond [0,1] so coords go negative
            # and >= dim; Python % matches the hardware i%n two's-
            # complement wrap for negative i.
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            def _ftexr_fw(_v):
                _iu = math.floor(_f32(_v[0] * TEX_W))
                _iv = math.floor(_f32(_v[1] * TEX_H))
                return TEX_TEXELS[(_iv % TEX_H) * TEX_W
                                  + (_iu % TEX_W)]
            if is_msaa:
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexr_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexr_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexmir:
            # NEAREST + MIRRORED_REPEAT (W_TX* f_twrap m=1): same
            # floor(u*w) integer coord as ftexr but the coord mirror-
            # folds — mm=i|-i-1, r=mm%(2n), reflect r>=n -> 2n-1-r.
            # uv spans beyond [0,1] so coords go negative and >= dim.
            def _mir(i, n):
                mm = i if i >= 0 else -i - 1
                r = mm % (2 * n)
                return (2 * n - 1 - r) if r >= n else r
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            def _ftexmir_fw(_v):
                _iu = math.floor(_f32(_v[0] * TEX_W))
                _iv = math.floor(_f32(_v[1] * TEX_H))
                return TEX_TEXELS[_mir(_iv, TEX_H) * TEX_W
                                  + _mir(_iu, TEX_W)]
            if is_msaa:
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexmir_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexmir_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexc:
            # NEAREST + CLAMP_TO_BORDER (W_TX* f_twrap m=3): same
            # floor(u*w) integer coord; a coord outside [0,dim) sets the
            # border flag -> W_TXD substitutes f_bord16(borderColor)
            # instead of fetching a texel.  borderColor is the raw
            # VkBorderColor; oracle maps {4,5}->opaque white, {2,3}->opaque
            # black, {0,1}->transparent (the real Vulkan enum order).
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            _bord = (0xFFFFFFFF if ftex_bc in (4, 5)
                     else 0xFF000000 if ftex_bc in (2, 3)
                     else 0x00000000)
            def _ftexc_fw(_v):
                _iu = math.floor(_f32(_v[0] * TEX_W))
                _iv = math.floor(_f32(_v[1] * TEX_H))
                if _iu < 0 or _iu >= TEX_W or _iv < 0 or _iv >= TEX_H:
                    return _bord
                return TEX_TEXELS[_iv * TEX_W + _iu]
            if is_msaa:
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexc_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexc_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexs:
            # NEAREST + RGBA8_SRGB + CLAMP_TO_EDGE: same floor(u*w)
            # integer coord + clamp as ftexn.  W_TXD decodes RGB through
            # the sRGB LUT (TO_LIN16 -> u16 linear) and leaves alpha
            # UNORM; W_TXG0/G1 then normalises each u16 channel
            # *1/65535 (0x37800080) to fp32 and the UNORM8 store
            # (cl_f32_u8) re-quantises.  RGB is NOT byte-identity — the
            # sRGB->linear->UNORM8 roundtrip reshapes the codes.
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            _K = _f32(struct.unpack('<f', struct.pack('<I', 0x37800080))[0])
            def _s8(b):                    # sRGB byte -> UNORM8 out
                return cl_f32_u8(_f32bits(
                    _f32(float(srgb_lut.TO_LIN16[b & 0xFF]) * _K)))
            def _n8(b):                    # UNORM byte -> UNORM8 out
                return cl_f32_u8(_f32bits(
                    _f32(float((b & 0xFF) * 0x101) * _K)))
            def _ftexs_fw(_v):
                _iu = int(_f32(_v[0] * TEX_W))
                _iv = int(_f32(_v[1] * TEX_H))
                _iu = 0 if _iu < 0 else (TEX_W - 1 if _iu >= TEX_W
                                         else _iu)
                _iv = 0 if _iv < 0 else (TEX_H - 1 if _iv >= TEX_H
                                         else _iv)
                _tw = TEX_TEXELS[_iv * TEX_W + _iu]
                return (_s8(_tw & 0xFF)
                        | (_s8((_tw >> 8) & 0xFF) << 8)
                        | (_s8((_tw >> 16) & 0xFF) << 16)
                        | (_n8((_tw >> 24) & 0xFF) << 24))
            if is_msaa:
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexs_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexs_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexgath:
            # OpImageGather + ConstOffset footprint (W_TX* gather arm):
            # 8.8 coord su=floor(u*w*256-128) identical to LINEAR; the
            # multi-texel uv keeps su,sv >= 0 so su>>8 == su>>>8.  The
            # four footprint texels (i0,j1),(i1,j1),(i1,j0),(i0,j0) are
            # CLAMP_TO_EDGE-wrapped and UNFILTERED; component picks one
            # channel (comp0->R byte0, comp1->G byte1) and the UNORM8
            # store is byte-identity.  g0 comp0 no offset:
            #   o.x=pt0.R=(iu,iv+1), o.y=pt3.R=(iu,iv).
            # g1 comp1 + ConstOffset(1,0) -> base iu+1, iv:
            #   o.z=pt0'.G=(iu+1,iv+1), o.w=pt2'.G=(iu+2,iv).
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            def _g(i, j, c):        # gather channel c of clamped texel
                _ci = 0 if i < 0 else (TEX_W - 1 if i >= TEX_W else i)
                _cj = 0 if j < 0 else (TEX_H - 1 if j >= TEX_H else j)
                return (TEX_TEXELS[_cj * TEX_W + _ci] >> (8 * c)) & 0xFF
            def _ftexgath_fw(_v):
                _su = int(math.floor(_f32(_v[0] * TEX_W * 256 - 128)))
                _sv = int(math.floor(_f32(_v[1] * TEX_H * 256 - 128)))
                _iu, _iv = _su >> 8, _sv >> 8
                return (_g(_iu, _iv + 1, 0)
                        | (_g(_iu, _iv, 0) << 8)
                        | (_g(_iu + 1, _iv + 1, 1) << 16)
                        | (_g(_iu + 2, _iv, 1) << 24))
            if is_msaa:
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexgath_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexgath_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexh:
            # NEAREST + RGBA16F (W_TX* fp16 arm): same floor(u*w) integer
            # coord + CLAMP_TO_EDGE as ftexs.  Each texel is 4 fp16
            # channels (8B); W_TXD widens fp16->fp32 exactly
            # (f_f16_f32), then the UNORM8 store runs f_f32_u8.  Oracle:
            # fp16 bits -> exact fp32 -> cl_f32_u8 per channel.
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            def _ftexh_fw(_v):
                _iu = int(_f32(_v[0] * TEX_W))
                _iv = int(_f32(_v[1] * TEX_H))
                _iu = 0 if _iu < 0 else (TEX_W - 1 if _iu >= TEX_W
                                         else _iu)
                _iv = 0 if _iv < 0 else (TEX_H - 1 if _iv >= TEX_H
                                         else _iv)
                _w0, _w1 = TEX16[_iv * TEX_W + _iu]
                return (f16u8(_w0 & 0xFFFF)
                        | (f16u8((_w0 >> 16) & 0xFFFF) << 8)
                        | (f16u8(_w1 & 0xFFFF) << 16)
                        | (f16u8((_w1 >> 16) & 0xFFFF) << 24))
            if is_msaa:
                _gm = gfx_interp_map(TRI, _uv4, VP, SC, list(mcov))
                _ns = 1 << msaa_ns
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0)
                    if not _mk:
                        exp_img.append(clr_w)
                        continue
                    _v = _gm.get((_px, _py))
                    _fw = _ftexh_fw(_v) if _v is not None else clr_w
                    _sw = [_fw if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
            else:
                _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _v = _gp.get((_px, _py))
                    exp_img.append(_ftexh_fw(_v)
                                   if _v is not None else clr_w)
        elif is_ftexlod:
            # explicit textureLod lod=1.5 -> le=24 q4.4; mipmapMode LINEAR
            # -> m0=1 (2x2), m1=2 (1x1), fw=(24&15)<<4=128.  Each mip runs
            # the LINEAR 8.8 coord floor(u*dim*256-128) + CLAMP_TO_EDGE
            # bilinear into acc (m0) / acc1 (m1); rr=(acc+0x8000)>>16 per
            # mip then rr=(rr0*(256-fw)+rr1*fw+128)>>8 -> *1/65535 ->
            # UNORM8.  Mirrors spirv_model img_op + tx_finish_pts.
            _K = struct.unpack('<f', struct.pack('<I', 0x37800080))[0]
            _fw = (24 & 0xF) << 4
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _mips = [(1, 2, 2), (2, 1, 1)]      # (level, w, h): m0=1,m1=2
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                _v = _gp.get((_px, _py))
                if _v is None:
                    exp_img.append(clr_w)
                    continue
                _acc = [[0] * 4, [0] * 4]
                for _mi, (_ml, _wm, _hm) in enumerate(_mips):
                    _su = int(math.floor(_f32(_v[0] * _wm * 256 - 128)))
                    _sv = int(math.floor(_f32(_v[1] * _hm * 256 - 128)))
                    _iu, _fu = _su >> 8, _su & 0xFF
                    _iv, _fv = _sv >> 8, _sv & 0xFF
                    for _du, _dv, _wu, _wv in (
                            (_iu, _iv, 256 - _fu, 256 - _fv),
                            (_iu + 1, _iv, _fu, 256 - _fv),
                            (_iu, _iv + 1, 256 - _fu, _fv),
                            (_iu + 1, _iv + 1, _fu, _fv)):
                        _cu = 0 if _du < 0 else (_wm - 1 if _du >= _wm
                                                 else _du)
                        _cv = 0 if _dv < 0 else (_hm - 1 if _dv >= _hm
                                                 else _dv)
                        _tw = _mtel(_ml, _cu, _cv)
                        _gw = _wu * _wv
                        for _c in range(4):
                            _acc[_mi][_c] += _gw * \
                                ((_tw >> (8 * _c)) & 0xFF) * 0x101
                _wb = []
                for _c in range(4):
                    _r0 = (0xFFFF if _acc[0][_c] + 0x8000 >= 0x100000000
                           else (_acc[0][_c] + 0x8000) >> 16)
                    _r1 = (0xFFFF if _acc[1][_c] + 0x8000 >= 0x100000000
                           else (_acc[1][_c] + 0x8000) >> 16)
                    _rr = (_r0 * (256 - _fw) + _r1 * _fw + 128) >> 8
                    _wb.append(_f32(float(_rr) * _K))
                exp_img.append(_u8pack(_wb))
        elif is_ftexi:
            # fs_mip implicit-LOD: uv=(FragCoord.x^2/128, vcol.y) ->
            # OpImageSampleImplicitLod.  ilod_v quad finite-differences
            # the coord across the 2x2 lane group -> rho2 -> SFU log2 ->
            # lam; then le=floor(lam*16) -> m0/m1/fw -> per-mip 8.8
            # bilinear + u16 trilinear, REPEAT wrap.  Built in the
            # spirv_model bit-domain (fadd/fsub/fmul/fdiv/ffma/f2i/i2f/
            # fp_minmax/sfu_eval) so every fp32 rounding matches RTL.
            _sm = spirv_model
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            # every lane position of every active (>=1 covered) quad —
            # covered lanes render, uncovered lanes are helper invocations
            # that still supply derivative coords.
            _pos = set()
            for (_px, _py) in _gp:
                _qx, _qy = _px & ~1, _py & ~1
                for _k in range(4):
                    _pos.add((_qx + (_k & 1), _qy + (_k >> 1)))
            _interp = gfx_interp_map(TRI, _uv4, VP, SC, _pos)
            # fragcoord.x^2/128 per pixel-x (FragCoord.x = px+0.5 exact)
            _fcu = [0] * CW
            for _x in range(CW):
                _fxb = _sm.f2b(_x + 0.5)
                _fcu[_x] = _sm.fdiv(_sm.fmul(_fxb, _fxb), _sm.f2b(128.0))
            # vcol.y interp bits per needed position
            _ivb = {p: _sm.f2b(_interp[p][1]) for p in _pos}
            _wf = _sm.i2f(4, True)              # mip0 w=h=4 -> 4.0
            _hf = _sm.i2f(4, True)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _K16 = 0x37800080                    # 1/65535 (UNORM finish)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                # quad base + this pixel's lane position
                _qx, _qy = _px & ~1, _py & ~1
                _li = (_px & 1) + 2 * (_py & 1)
                # 4 lane coords: (uvx,uvy) fp32 bits; lane k -> pixel
                # (qx+(k&1), qy+(k>>1))
                _vc = []
                for _k in range(4):
                    _lx = _qx + (_k & 1)
                    _ly = _qy + (_k >> 1)
                    _vc.append((_fcu[_lx], _ivb[(_lx, _ly)]))
                # ilod_v: x-pair li|1/li&~1, y-pair li|2/li&~2
                _ax = _sm.fmul(_sm.fsub(_vc[_li | 1][0],
                                        _vc[_li & ~1][0]), _wf)
                _bx = _sm.fmul(_sm.fsub(_vc[_li | 1][1],
                                        _vc[_li & ~1][1]), _hf)
                _ay = _sm.fmul(_sm.fsub(_vc[_li | 2][0],
                                        _vc[_li & ~2][0]), _wf)
                _by = _sm.fmul(_sm.fsub(_vc[_li | 2][1],
                                        _vc[_li & ~2][1]), _hf)
                _dx2 = _sm.ffma(_bx, _bx, _sm.fmul(_ax, _ax))
                _dy2 = _sm.ffma(_by, _by, _sm.fmul(_ay, _ay))
                _rho2 = _sm.fp_minmax(_dx2, _dy2, True)
                _lg = _sm.sfu_tables.sfu_eval(30,
                                              [[_rho2, 0, 0, 0]])[0]
                _lam = _sm.fmul(_lg, 0x3F000000)     # *0.5
                # le = floor(lam*16) clamped [0,64]; mip LINEAR select
                _le = _sm.s32(_sm.f2i(_sm.ffma(_lam, 0x41800000, 0),
                                      False, 'RDN'))
                _le = min(max(_le, 0), 64)
                _m0 = min(_le >> 4, 2)
                _m1 = min(_m0 + 1, 2)
                _fw = (_le & 0xF) << 4
                _tril = _m1 != _m0
                # this pixel's sample coord (u=fragcoord^2/128, v=vcol.y)
                _ub = _fcu[_px]
                _vb = _ivb[(_px, _py)]
                _acc = [[0] * 4, [0] * 4]
                for _slot, _m in (((0, _m0), (1, _m1)) if _tril
                                  else ((0, _m0),)):
                    _wm = MIP_DIM[_m]
                    _hm = MIP_DIM[_m]
                    _su = _sm.s32(_sm.f2i(
                        _sm.ffma(_ub, _sm.i2f(_wm << 8, True), _cst),
                        False, 'RDN'))
                    _sv = _sm.s32(_sm.f2i(
                        _sm.ffma(_vb, _sm.i2f(_hm << 8, True), _cst),
                        False, 'RDN'))
                    _iu, _fu = _su >> 8, _su & 0xFF
                    _iv, _fv = _sv >> 8, _sv & 0xFF
                    for _du, _dv, _wu, _wv in (
                            (_iu, _iv, 256 - _fu, 256 - _fv),
                            (_iu + 1, _iv, _fu, 256 - _fv),
                            (_iu, _iv + 1, 256 - _fu, _fv),
                            (_iu + 1, _iv + 1, _fu, _fv)):
                        _cu = _du % _wm          # REPEAT (m=0)
                        _cv = _dv % _hm
                        _tw = _mtel(_m, _cu, _cv)
                        _gw = _wu * _wv
                        for _c in range(4):
                            _acc[_slot][_c] += _gw * \
                                ((_tw >> (8 * _c)) & 0xFF) * 0x101
                _wb = 0
                for _c in range(4):
                    _r0 = (0xFFFF if _acc[0][_c] + 0x8000 >= 0x100000000
                           else (_acc[0][_c] + 0x8000) >> 16)
                    if _tril:
                        _r1 = (0xFFFF if _acc[1][_c] + 0x8000
                               >= 0x100000000
                               else (_acc[1][_c] + 0x8000) >> 16)
                        _rr = (_r0 * (256 - _fw) + _r1 * _fw + 128) >> 8
                    else:
                        _rr = _r0
                    _wbb = _sm.fmul(_sm.i2f(_rr, True), _K16)
                    _wb |= cl_f32_u8(_wbb) << (8 * _c)
                exp_img.append(_wb)
        elif is_ftexbias:
            # fs_tex_bias OpImageSampleImplicitLod(87) Bias %vcol.z:
            # coord=vcol.xy (SAME smooth-interp coord family as ftexq,
            # NOT fragcoord) -> ilod_v quad finite-differences -> lambda;
            # then lod_in=fadd(lambda, bias) where bias=vcol.z is the
            # per-pixel interpolated (0.6-uv.y)*4 -> le -> mip ->
            # trilinear over the shared 3-mip image.  The per-vertex
            # bias is rebuilt in fp32 (FSub 0.6-uv.y, FMul *4.0) BEFORE
            # gfx_interp_map interpolates vcol.z — matching the VS.
            _sm = spirv_model
            def _bz(_v):
                return _sm.b2f(_sm.fmul(_sm.fsub(_sm.f2b(0.6),
                                                 _sm.f2b(_v)),
                                        _sm.f2b(4.0)))
            _uv4 = [(u, v, _bz(v), 1.0) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _pos = set()
            for (_px, _py) in _gp:
                _qx, _qy = _px & ~1, _py & ~1
                for _k in range(4):
                    _pos.add((_qx + (_k & 1), _qy + (_k >> 1)))
            _interp = gfx_interp_map(TRI, _uv4, VP, SC, _pos)
            # interpolated (u,v,bias) fp32 bits per needed position
            _iu_b = {p: _sm.f2b(_interp[p][0]) for p in _pos}
            _iv_b = {p: _sm.f2b(_interp[p][1]) for p in _pos}
            _ib_b = {p: _sm.f2b(_interp[p][2]) for p in _pos}
            _wf = _sm.i2f(4, True)              # mip0 w=h=4 -> 4.0
            _hf = _sm.i2f(4, True)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _K16 = 0x37800080                    # 1/65535 (UNORM finish)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _qx, _qy = _px & ~1, _py & ~1
                _li = (_px & 1) + 2 * (_py & 1)
                # 4 lane coords: (u,v) fp32 bits from the smooth
                # vcol.xy interp; lane k -> pixel (qx+(k&1),qy+(k>>1))
                _vc = []
                for _k in range(4):
                    _lx = _qx + (_k & 1)
                    _ly = _qy + (_k >> 1)
                    _vc.append((_iu_b[(_lx, _ly)], _iv_b[(_lx, _ly)]))
                # ilod_v: x-pair li|1/li&~1, y-pair li|2/li&~2
                _ax = _sm.fmul(_sm.fsub(_vc[_li | 1][0],
                                        _vc[_li & ~1][0]), _wf)
                _bx = _sm.fmul(_sm.fsub(_vc[_li | 1][1],
                                        _vc[_li & ~1][1]), _hf)
                _ay = _sm.fmul(_sm.fsub(_vc[_li | 2][0],
                                        _vc[_li & ~2][0]), _wf)
                _by = _sm.fmul(_sm.fsub(_vc[_li | 2][1],
                                        _vc[_li & ~2][1]), _hf)
                _dx2 = _sm.ffma(_bx, _bx, _sm.fmul(_ax, _ax))
                _dy2 = _sm.ffma(_by, _by, _sm.fmul(_ay, _ay))
                _rho2 = _sm.fp_minmax(_dx2, _dy2, True)
                _lg = _sm.sfu_tables.sfu_eval(30,
                                              [[_rho2, 0, 0, 0]])[0]
                _lam = _sm.fmul(_lg, 0x3F000000)     # *0.5
                # Bias operand: lod_in = fadd(lambda, bias) BEFORE the
                # q4.4 quantize (model order lambda+bias -> le).
                _lam = _sm.fadd(_lam, _ib_b[(_px, _py)])
                _le = _sm.s32(_sm.f2i(_sm.ffma(_lam, 0x41800000, 0),
                                      False, 'RDN'))
                _le = min(max(_le, 0), 64)
                _m0 = min(_le >> 4, 2)
                _m1 = min(_m0 + 1, 2)
                _fw = (_le & 0xF) << 4
                _tril = _m1 != _m0
                # this pixel's sample coord = interp vcol.xy
                _ub = _iu_b[(_px, _py)]
                _vb = _iv_b[(_px, _py)]
                _acc = [[0] * 4, [0] * 4]
                for _slot, _m in (((0, _m0), (1, _m1)) if _tril
                                  else ((0, _m0),)):
                    _wm = MIP_DIM[_m]
                    _hm = MIP_DIM[_m]
                    _su = _sm.s32(_sm.f2i(
                        _sm.ffma(_ub, _sm.i2f(_wm << 8, True), _cst),
                        False, 'RDN'))
                    _sv = _sm.s32(_sm.f2i(
                        _sm.ffma(_vb, _sm.i2f(_hm << 8, True), _cst),
                        False, 'RDN'))
                    _iu, _fu = _su >> 8, _su & 0xFF
                    _iv, _fv = _sv >> 8, _sv & 0xFF
                    for _du, _dv, _wu, _wv in (
                            (_iu, _iv, 256 - _fu, 256 - _fv),
                            (_iu + 1, _iv, _fu, 256 - _fv),
                            (_iu, _iv + 1, 256 - _fu, _fv),
                            (_iu + 1, _iv + 1, _fu, _fv)):
                        _cu = _du % _wm          # REPEAT (m=0)
                        _cv = _dv % _hm
                        _tw = _mtel(_m, _cu, _cv)
                        _gw = _wu * _wv
                        for _c in range(4):
                            _acc[_slot][_c] += _gw * \
                                ((_tw >> (8 * _c)) & 0xFF) * 0x101
                _wb = 0
                for _c in range(4):
                    _r0 = (0xFFFF if _acc[0][_c] + 0x8000 >= 0x100000000
                           else (_acc[0][_c] + 0x8000) >> 16)
                    if _tril:
                        _r1 = (0xFFFF if _acc[1][_c] + 0x8000
                               >= 0x100000000
                               else (_acc[1][_c] + 0x8000) >> 16)
                        _rr = (_r0 * (256 - _fw) + _r1 * _fw + 128) >> 8
                    else:
                        _rr = _r0
                    _wbb = _sm.fmul(_sm.i2f(_rr, True), _K16)
                    _wb |= cl_f32_u8(_wbb) << (8 * _c)
                exp_img.append(_wb)
        elif is_ftexq:
            # fs_tex_qlod OpImageQueryLod(105): SAME ilod_v quad-
            # derivative lambda as ftexi but the coord is vcol.xy — the
            # smooth varying's (u,v) components 0,1 interp'd at each
            # lane (NO FragCoord term) — and NO texel fetch: the result
            # is {clamped lambda, raw lambda}:  le=floor(lam*16) clamped
            # [0,64]; lec=min(le,(lvl-1)*16)=min(le,32) for the 3-mip
            # image; wb0=fmul(i2f(lec),0x3D800000)=lec*2^-4 (clamped
            # lambda), wb1=lam (raw).  FS then emits
            # o=vec4(l.x*0.25, l.y*0.125+0.5, 0, 1) -> UNORM8.
            _sm = spirv_model
            _uv4 = [(u, v, 0.0, 1.0) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _pos = set()
            for (_px, _py) in _gp:
                _qx, _qy = _px & ~1, _py & ~1
                for _k in range(4):
                    _pos.add((_qx + (_k & 1), _qy + (_k >> 1)))
            _interp = gfx_interp_map(TRI, _uv4, VP, SC, _pos)
            # per-lane coord = (vcol.x, vcol.y) interp -> fp32 bits
            _ic = {p: (_sm.f2b(_interp[p][0]), _sm.f2b(_interp[p][1]))
                   for p in _pos}
            _wf = _sm.i2f(4, True)              # mip0 w=h=4 -> 4.0
            _hf = _sm.i2f(4, True)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _qx, _qy = _px & ~1, _py & ~1
                _li = (_px & 1) + 2 * (_py & 1)
                _vc = []
                for _k in range(4):
                    _lx = _qx + (_k & 1)
                    _ly = _qy + (_k >> 1)
                    _vc.append(_ic[(_lx, _ly)])
                # ilod_v: x-pair li|1/li&~1, y-pair li|2/li&~2
                _ax = _sm.fmul(_sm.fsub(_vc[_li | 1][0],
                                        _vc[_li & ~1][0]), _wf)
                _bx = _sm.fmul(_sm.fsub(_vc[_li | 1][1],
                                        _vc[_li & ~1][1]), _hf)
                _ay = _sm.fmul(_sm.fsub(_vc[_li | 2][0],
                                        _vc[_li & ~2][0]), _wf)
                _by = _sm.fmul(_sm.fsub(_vc[_li | 2][1],
                                        _vc[_li & ~2][1]), _hf)
                _dx2 = _sm.ffma(_bx, _bx, _sm.fmul(_ax, _ax))
                _dy2 = _sm.ffma(_by, _by, _sm.fmul(_ay, _ay))
                _rho2 = _sm.fp_minmax(_dx2, _dy2, True)
                _lg = _sm.sfu_tables.sfu_eval(30,
                                              [[_rho2, 0, 0, 0]])[0]
                _lam = _sm.fmul(_lg, 0x3F000000)     # raw lambda
                # le=floor(lam*16) clamped [0,64]; lec=min(le,32)
                _le = _sm.s32(_sm.f2i(_sm.ffma(_lam, 0x41800000, 0),
                                      False, 'RDN'))
                _le = min(max(_le, 0), 64)
                _lec = min(_le, 32)
                _wb0 = _sm.fmul(_sm.i2f(_lec, True), 0x3D800000)
                # FS output: R=l.x*0.25, G=l.y*0.125+0.5, B=0, A=1
                _r = cl_f32_u8(_sm.fmul(_wb0, 0x3E800000))
                _g = cl_f32_u8(_sm.fadd(_sm.fmul(_lam, 0x3E000000),
                                        0x3F000000))
                exp_img.append(_r | (_g << 8) | (0xFF << 24))
        elif is_ftexpj:
            # fs_texprojl OpImageSampleProjExplicitLod lod=0: coord =
            # (vcol.xy, vcol.z) -> W_TXJ divides xy/z wave-wide ->
            # explicit lod0 -> mip0 LINEAR bilinear at the DIVIDED
            # coord, REPEAT wrap.  Explicit lod -> NO quad derivatives,
            # so only covered pixels (gfx_grad_pixels) are needed —
            # helper lanes do not run.  vcol = (u, v, 0.4+1.4u,
            # 0.3+1.0v) per vs_texzw; the per-vertex z/w are rebuilt
            # with the same FMul/FAdd fp32 sequence.
            _sm = spirv_model
            def _zw(_u, _v):
                _zu = _sm.b2f(_sm.fadd(_sm.f2b(0.4),
                                       _sm.fmul(_sm.f2b(1.4),
                                                _sm.f2b(_u))))
                _wv = _sm.b2f(_sm.fadd(_sm.f2b(0.3),
                                       _sm.fmul(_sm.f2b(1.0),
                                                _sm.f2b(_v))))
                return _zu, _wv
            _uv4 = [(u, v, *_zw(u, v)) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _K16 = 0x37800080                    # 1/65535 (UNORM finish)
            _w8 = _sm.i2f(4 << 8, True)          # mip0 w=h=4 -> 1024.0
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _u, _v, _z, _w2 = _gp[(_px, _py)]
                _du = _sm.fdiv(_sm.f2b(_u), _sm.f2b(_z))
                _dv = _sm.fdiv(_sm.f2b(_v), _sm.f2b(_z))
                # mip0 4x4: 8.8 coord floor(d*w*256-128)
                _su = _sm.s32(_sm.f2i(
                    _sm.ffma(_du, _w8, _cst), False, 'RDN'))
                _sv = _sm.s32(_sm.f2i(
                    _sm.ffma(_dv, _w8, _cst), False, 'RDN'))
                _iu, _fu = _su >> 8, _su & 0xFF
                _iv, _fv = _sv >> 8, _sv & 0xFF
                _acc = [0, 0, 0, 0]
                for _e0, _e1, _wu, _wv in (
                        (_iu, _iv, 256 - _fu, 256 - _fv),
                        (_iu + 1, _iv, _fu, 256 - _fv),
                        (_iu, _iv + 1, 256 - _fu, _fv),
                        (_iu + 1, _iv + 1, _fu, _fv)):
                    _cu = _e0 % 4               # REPEAT mod w=4
                    _cv = _e1 % 4
                    _tw = TEX_TEXELS[_cv * TEX_W + _cu]
                    _gw = _wu * _wv
                    for _c in range(4):
                        _acc[_c] += _gw * \
                            ((_tw >> (8 * _c)) & 0xFF) * 0x101
                _wb = 0
                for _c in range(4):
                    _rr = (0xFFFF if _acc[_c] + 0x8000 >= 0x100000000
                           else (_acc[_c] + 0x8000) >> 16)
                    _wbb = _sm.fmul(_sm.i2f(_rr, True), _K16)
                    _wb |= cl_f32_u8(_wbb) << (8 * _c)
                exp_img.append(_wb)
        elif is_ftexary:
            # fs_tex_ary OpImageSampleExplicitLod lod=0: coord =
            # vec3(vcol.xy, vcol.w) -> W_TXJ layer=RNE(coord.z)=RNE(vcol.w)
            # in {0,1}, then mip0 LINEAR bilinear at coord.xy=vcol.xy
            # inside that layer, CLAMP_TO_EDGE wrap.  Explicit lod -> NO
            # quad derivatives -> covered pixels only.  vcol =
            # (u, v, 0.4+1.4u, 0.3+1.0v) per vs_texzw; _gp gives the
            # interpolated (u,v,z,w); layer uses the w component, the
            # bilinear coord uses xy directly (NO projective divide).
            _sm = spirv_model
            def _zw(_u, _v):
                _zu = _sm.b2f(_sm.fadd(_sm.f2b(0.4),
                                       _sm.fmul(_sm.f2b(1.4),
                                                _sm.f2b(_u))))
                _wv = _sm.b2f(_sm.fadd(_sm.f2b(0.3),
                                       _sm.fmul(_sm.f2b(1.0),
                                                _sm.f2b(_v))))
                return _zu, _wv
            _uv4 = [(u, v, *_zw(u, v)) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _K16 = 0x37800080                    # 1/65535 (UNORM finish)
            _w8 = _sm.i2f(4 << 8, True)          # mip0 w=h=4 -> 1024.0
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _u, _v, _z, _lw = _gp[(_px, _py)]
                _ly = _sm.s32(_sm.f2i(_sm.f2b(_lw),
                                     False, 'RNE')) & 0xFFFF
                # coord.xy = vcol.xy directly; mip0 4x4: 8.8 coord
                # floor(d*w*256-128) via the bit-domain ffma chain.
                _su = _sm.s32(_sm.f2i(
                    _sm.ffma(_sm.f2b(_u), _w8, _cst), False, 'RDN'))
                _sv = _sm.s32(_sm.f2i(
                    _sm.ffma(_sm.f2b(_v), _w8, _cst), False, 'RDN'))
                _iu, _fu = _su >> 8, _su & 0xFF
                _iv, _fv = _sv >> 8, _sv & 0xFF
                _acc = [0, 0, 0, 0]
                for _e0, _e1, _wu, _wv in (
                        (_iu, _iv, 256 - _fu, 256 - _fv),
                        (_iu + 1, _iv, _fu, 256 - _fv),
                        (_iu, _iv + 1, 256 - _fu, _fv),
                        (_iu + 1, _iv + 1, _fu, _fv)):
                    # CLAMP_TO_EDGE (sampler default m=2): corner index
                    # clamps to [0,dim) — v=0 verts give iv=-1 -> row 0.
                    _cu = 0 if _e0 < 0 else (TEX_W - 1 if _e0 >= TEX_W
                                             else _e0)
                    _cv = 0 if _e1 < 0 else (TEX_H - 1 if _e1 >= TEX_H
                                             else _e1)
                    _tw = _atel(_ly, _cu, _cv)
                    _gw = _wu * _wv
                    for _c in range(4):
                        _acc[_c] += _gw * \
                            ((_tw >> (8 * _c)) & 0xFF) * 0x101
                _wb = 0
                for _c in range(4):
                    _rr = (0xFFFF if _acc[_c] + 0x8000 >= 0x100000000
                           else (_acc[_c] + 0x8000) >> 16)
                    _wbb = _sm.fmul(_sm.i2f(_rr, True), _K16)
                    _wb |= cl_f32_u8(_wbb) << (8 * _c)
                exp_img.append(_wb)
        elif is_ftexdpi or is_ftexdpe:
            # fs_texshpi/fs_texshpe OpImageSampleProjDref{Implicit,
            # Explicit}Lod(93/94): Coordinate=vec4(u,v,q,q), Dref=dref
            # -> W_TXJ divides coord.xy by q=vcol.w wave-wide -> (for
            # the implicit form) quad finite-differences of the DIVIDED
            # coord -> lambda -> le -> mip; single-mip D16 clamps to 0
            # for BOTH forms -> mip0 LINEAR PCF at the divided coord,
            # REPEAT wrap.  Covered pixels only (_gp); helper lanes
            # feed derivatives but emit nothing and lambda is moot on a
            # single-mip map.  vcol=(u,v,dref,q); per-vertex dref/q are
            # rebuilt with the same FMul/FAdd fp32 sequence as the VS.
            _sm = spirv_model
            def _dr(_u, _v):
                _a = _sm.fadd(_sm.f2b(0.15),
                              _sm.fmul(_sm.f2b(0.6), _sm.f2b(_u)))
                _b = _sm.fmul(_sm.f2b(0.15), _sm.f2b(_v))
                return _sm.b2f(_sm.fadd(_a, _b))
            def _dq(_u, _v):
                _a = _sm.fadd(_sm.f2b(0.65),
                              _sm.fmul(_sm.f2b(0.55), _sm.f2b(_u)))
                _b = _sm.fmul(_sm.f2b(0.30), _sm.f2b(_v))
                return _sm.b2f(_sm.fadd(_a, _b))
            _uv4 = [(u, v, _dr(u, v), _dq(u, v)) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _w8 = _sm.i2f(4 << 8, True)          # mip0 w=h=4 -> 1024.0
            _K24 = 0x33800000                    # 2^-24 dref weight scale
            _ONE = 0x3F800000                    # 1.0f
            _HALF = _sm.f2b(0.5)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _u, _v, _dref, _q = _gp[(_px, _py)]
                # W_TXJ: coord.xy /= q (vcol.w) in fp32, wave-wide.
                _du = _sm.fdiv(_sm.f2b(_u), _sm.f2b(_q))
                _dv = _sm.fdiv(_sm.f2b(_v), _sm.f2b(_q))
                _su = _sm.s32(_sm.f2i(
                    _sm.ffma(_du, _w8, _cst), False, 'RDN'))
                _sv = _sm.s32(_sm.f2i(
                    _sm.ffma(_dv, _w8, _cst), False, 'RDN'))
                _iu, _fu = _su >> 8, _su & 0xFF
                _iv, _fv = _sv >> 8, _sv & 0xFF
                # ref16 = round(clamp01(dref)*65535) & 0xFFFF (D16 u16)
                _ref16 = _sm.s32(_sm.f2i(
                    _sm.fmul(_sm.f01(_sm.f2b(_dref)), 0x477FFF00),
                    False, 'RNE')) & 0xFFFF
                _facc = 0                          # fp32 bits acc
                for _e0, _e1, _wu, _wv in (
                        (_iu, _iv, 256 - _fu, 256 - _fv),
                        (_iu + 1, _iv, _fu, 256 - _fv),
                        (_iu, _iv + 1, 256 - _fu, _fv),
                        (_iu + 1, _iv + 1, _fu, _fv)):
                    _cu = _e0 % 4               # REPEAT mod w=4
                    _cv = _e1 % 4
                    _cm = _sm.f_dcmp(_ref16, _dtel(_cu, _cv), 3)
                    _fc = _ONE if _cm else 0
                    _wi = _wu * _wv * 256
                    _wf = _sm.fmul(_sm.i2f(_wi, True), _K24)
                    _facc = _sm.ffma(_wf, _fc, _facc)
                _rb = _facc
                _gb = _sm.fmul(_rb, _HALF)
                _bb = _sm.fsub(_ONE, _rb)
                _wb = 0
                for _cb, _sh in ((_rb, 0), (_gb, 8), (_bb, 16),
                                 (_ONE, 24)):
                    _wb |= cl_f32_u8(_cb) << _sh
                exp_img.append(_wb)
        elif is_ftexdg:
            # fs_texshg OpImageDrefGather(97): coord=vec2(vcol.xy),
            # dref=vcol.z -> gathers the 2x2 footprint around the mip0
            # texel (CLAMP_TO_EDGE), each of the 4 points runs
            # f_dcmp(ref16, depth16, LESS_OR_EQUAL) -> wb[gi]=1.0/0.0
            # with NO filtering.  Single-mip D16 -> mip0; implicit
            # lambda moot.  Result order (i0,j1),(i1,j1),(i1,j0),(i0,j0)
            # -> FS out=(g.x, g.y*0.5, 1-g.z, g.w).  Covered pixels
            # only (_gp); vs_texsh supplies vcol=(u,v,dref,1.0).
            _sm = spirv_model
            def _dr(_u, _v):
                _a = _sm.fadd(_sm.f2b(0.15),
                              _sm.fmul(_sm.f2b(0.6), _sm.f2b(_u)))
                _b = _sm.fmul(_sm.f2b(0.15), _sm.f2b(_v))
                return _sm.b2f(_sm.fadd(_a, _b))
            _uv4 = [(u, v, _dr(u, v), 1.0) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _w8 = _sm.i2f(4 << 8, True)          # mip0 w=h=4 -> 1024.0
            _ONE = 0x3F800000                    # 1.0f
            _HALF = _sm.f2b(0.5)
            def _cl(_i):
                return 0 if _i < 0 else (TEX_W - 1 if _i >= TEX_W else _i)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _u, _v, _dref, _wv = _gp[(_px, _py)]
                _su = _sm.s32(_sm.f2i(
                    _sm.ffma(_sm.f2b(_u), _w8, _cst), False, 'RDN'))
                _sv = _sm.s32(_sm.f2i(
                    _sm.ffma(_sm.f2b(_v), _w8, _cst), False, 'RDN'))
                _iu, _iv = _su >> 8, _sv >> 8
                # CLAMP_TO_EDGE footprint texels (iu,iu+1)x(iv,iv+1)
                _u0, _u1 = _cl(_iu), _cl(_iu + 1)
                _v0, _v1 = _cl(_iv), _cl(_iv + 1)
                # ref16 = round(clamp01(dref)*65535) & 0xFFFF (D16 u16)
                _ref16 = _sm.s32(_sm.f2i(
                    _sm.fmul(_sm.f01(_sm.f2b(_dref)), 0x477FFF00),
                    False, 'RNE')) & 0xFFFF
                # pts order -> result components: wb[gi]=1.0/0.0
                _c = [(_ONE if _sm.f_dcmp(_ref16, _dtel(cu, cv), 3)
                       else 0)
                      for (cu, cv) in ((_u0, _v1), (_u1, _v1),
                                       (_u1, _v0), (_u0, _v0))]
                _rb = _c[0]
                _gb = _sm.fmul(_c[1], _HALF)     # g.y * 0.5
                _bb = _sm.fsub(_ONE, _c[2])      # 1 - g.z
                _ab = _c[3]
                _wb = 0
                for _cb, _sh in ((_rb, 0), (_gb, 8), (_bb, 16),
                                 (_ab, 24)):
                    _wb |= cl_f32_u8(_cb) << _sh
                exp_img.append(_wb)
        elif is_ftexd:
            # fs_texshl/fs_texshi OpImageSampleDref{Explicit,Implicit}Lod:
            # coord = vec3(vcol.xy, vcol.z) -> dref=vcol.z quantized to
            # ref16 (D16_UNORM u16 domain) -> mip0 LINEAR PCF: each of
            # the 4 bilinear corners runs f_dcmp(ref16, depth16,
            # LESS_OR_EQUAL=3) -> fc=1.0/0.0, weighted by gw/65536 into
            # a compare fraction r; out=(r, r*0.5, 1-r, 1).  Single-mip
            # D16 -> implicit lambda clamps to mip0, so explicit and
            # implicit produce the SAME covered-pixel PCF (the implicit
            # opcode still runs its quad-derivative lambda in RTL).
            # Covered pixels only via _gp.  vcol = (u, v, dref, 1.0)
            # per vs_texsh; _gp gives the interpolated tuple.
            _sm = spirv_model
            def _dr(_u, _v):
                # VS: vcol.z = (0.15 + 0.6*u) + 0.15*v, fp32 chain.
                _a = _sm.fadd(_sm.f2b(0.15),
                              _sm.fmul(_sm.f2b(0.6), _sm.f2b(_u)))
                _b = _sm.fmul(_sm.f2b(0.15), _sm.f2b(_v))
                return _sm.b2f(_sm.fadd(_a, _b))
            _uv4 = [(u, v, _dr(u, v), 1.0) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _w8 = _sm.i2f(4 << 8, True)          # mip0 w=h=4 -> 1024.0
            _K24 = 0x33800000                    # 2^-24 dref weight scale
            _ONE = 0x3F800000                    # 1.0f
            _HALF = _sm.f2b(0.5)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _u, _v, _dref, _wv = _gp[(_px, _py)]
                # ref16 = round(clamp01(dref)*65535) & 0xFFFF (D16 u16)
                _ref16 = _sm.s32(_sm.f2i(
                    _sm.fmul(_sm.f01(_sm.f2b(_dref)), 0x477FFF00),
                    False, 'RNE')) & 0xFFFF
                _su = _sm.s32(_sm.f2i(
                    _sm.ffma(_sm.f2b(_u), _w8, _cst), False, 'RDN'))
                _sv = _sm.s32(_sm.f2i(
                    _sm.ffma(_sm.f2b(_v), _w8, _cst), False, 'RDN'))
                _iu, _fu = _su >> 8, _su & 0xFF
                _iv, _fv = _sv >> 8, _sv & 0xFF
                _facc = 0                          # fp32 bits acc
                for _e0, _e1, _wu, _wv in (
                        (_iu, _iv, 256 - _fu, 256 - _fv),
                        (_iu + 1, _iv, _fu, 256 - _fv),
                        (_iu, _iv + 1, 256 - _fu, _fv),
                        (_iu + 1, _iv + 1, _fu, _fv)):
                    # CLAMP_TO_EDGE corner index -> [0,dim)
                    _cu = 0 if _e0 < 0 else (TEX_W - 1 if _e0 >= TEX_W
                                             else _e0)
                    _cv = 0 if _e1 < 0 else (TEX_H - 1 if _e1 >= TEX_H
                                             else _e1)
                    # f_dcmp(ref16, depth16, LESS_OR_EQUAL=3): ref<=dep
                    _cm = _sm.f_dcmp(_ref16, _dtel(_cu, _cv), 3)
                    _fc = _ONE if _cm else 0
                    # wi = gw*(256-fw), fw=0 single-mip -> gw*256;
                    # wf = i2f(wi)*2^-24 normalises corner weight /65536
                    _wi = _wu * _wv * 256
                    _wf = _sm.fmul(_sm.i2f(_wi, True), _K24)
                    _facc = _sm.ffma(_wf, _fc, _facc)
                # r = facc (fp32 fraction 0..1); out=(r,r*0.5,1-r,1)
                _rb = _facc
                _gb = _sm.fmul(_rb, _HALF)
                _bb = _sm.fsub(_ONE, _rb)
                _wb = 0
                for _cb, _sh in ((_rb, 0), (_gb, 8), (_bb, 16),
                                 (_ONE, 24)):
                    _wb |= cl_f32_u8(_cb) << _sh
                exp_img.append(_wb)
        elif is_ftexfetch:
            # fs_texfetch OpImageFetch(95): coord=ivec2(gl_FragCoord.xy)
            # &3 -> integer texel (px&3,py&3) on the 4x4
            # R8G8B8A8_UINT map, lod=0, NO filtering/wrap — bounds check
            # only (always in-range for the tiled coord).  Decode
            # fc=[b0,b1,b2,b3] raw uint8 -> uvec4; FS does vec4(t)/255
            # -> per-channel fdiv(i2f(u),255.0)->u8.  Coverage is the
            # triangle footprint (gl_FragCoord builtin, not a varying).
            _sm = spirv_model
            _cov = gfx_tri_coverage(TRI, VP, SC, CW, CH,
                                    front_ccw=1, cull=2)
            _I255 = _sm.f2b(255.0)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _cov:
                    exp_img.append(clr_w)
                    continue
                _tw = _utel(_px & 3, _py & 3)
                _wb = 0
                for _c in range(4):
                    _u = (_tw >> (8 * _c)) & 0xFF
                    _fc = _sm.fdiv(_sm.i2f(_u, True), _I255)
                    _wb |= cl_f32_u8(_fc) << (8 * _c)
                exp_img.append(_wb)
        elif is_ftexu32:
            # fs_texfetch32 OpImageFetch(95) on R32_UINT: coord=
            # ivec2(gl_FragCoord.xy)&3 -> integer texel (px&3,py&3),
            # lod=0, NO filtering/wrap.  tx_decode fmt10 packs the u32
            # into fc[0] (fc[3]=1) -> uvec4(u32,0,0,1); FS spreads the
            # u32's 4 bytes into RGBA/255 -> per-channel
            # fdiv(i2f(byte),255)->u8.  Byte c of _u32tel -> channel c.
            _sm = spirv_model
            _cov = gfx_tri_coverage(TRI, VP, SC, CW, CH,
                                    front_ccw=1, cull=2)
            _I255 = _sm.f2b(255.0)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _cov:
                    exp_img.append(clr_w)
                    continue
                _tw = _u32tel(_px & 3, _py & 3)
                _wb = 0
                for _c in range(4):
                    _u = (_tw >> (8 * _c)) & 0xFF
                    _fc = _sm.fdiv(_sm.i2f(_u, True), _I255)
                    _wb |= cl_f32_u8(_fc) << (8 * _c)
                exp_img.append(_wb)
        elif is_ftexrgba32:
            # fs_tex_rgba32 OpImageFetch(95) on R32G32B32A32_UINT:
            # coord=ivec2(gl_FragCoord.xy)&3 -> integer texel, lod=0,
            # NO filtering/wrap.  tx_decode fmt11 packs 4 u32 channels
            # (by[4c..4c+3] LE) -> uvec4(r,g,b,a); FS does
            # vec4(float(t)/2^32) -> per-channel fdiv(i2f(u32),2^32)
            # ->u8.  _rgba32tel returns the 4 channel u32 words.
            _sm = spirv_model
            _cov = gfx_tri_coverage(TRI, VP, SC, CW, CH,
                                    front_ccw=1, cull=2)
            _I32 = _sm.f2b(4294967296.0)        # 2^32 (exact fp32)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _cov:
                    exp_img.append(clr_w)
                    continue
                _tw = _rgba32tel(_px & 3, _py & 3)
                _wb = 0
                for _c in range(4):
                    _fc = _sm.fdiv(_sm.i2f(_tw[_c], True), _I32)
                    _wb |= cl_f32_u8(_fc) << (8 * _c)
                exp_img.append(_wb)
        elif is_ftexpi:
            # fs_texproji OpImageSampleProjImplicitLod: coord =
            # (vcol.xy, vcol.z) -> W_TXJ divides xy/z wave-wide ->
            # quad finite-differences the DIVIDED coord -> lambda ->
            # le -> m0/m1/fw -> per-mip 8.8 bilinear + u16 trilinear,
            # REPEAT wrap over the 3-mip image.  Identical tail to
            # ftexi; only the coord source differs — each lane's coord
            # is (fdiv(u,z), fdiv(v,z)) of the interpolated vcol.
            _sm = spirv_model
            def _zw(_u, _v):
                _zu = _sm.b2f(_sm.fadd(_sm.f2b(0.4),
                                       _sm.fmul(_sm.f2b(1.4),
                                                _sm.f2b(_u))))
                _wv = _sm.b2f(_sm.fadd(_sm.f2b(0.3),
                                       _sm.fmul(_sm.f2b(1.0),
                                                _sm.f2b(_v))))
                return _zu, _wv
            _uv4 = [(u, v, *_zw(u, v)) for (u, v) in TEX_UV]
            _gp = gfx_grad_pixels(TRI, _uv4, VP, SC, CW, CH, 1, 2)
            _pos = set()
            for (_px, _py) in _gp:
                _qx, _qy = _px & ~1, _py & ~1
                for _k in range(4):
                    _pos.add((_qx + (_k & 1), _qy + (_k >> 1)))
            _interp = gfx_interp_map(TRI, _uv4, VP, SC, _pos)
            # per-lane DIVIDED coord bits: (fdiv(u,z), fdiv(v,z))
            _dc = {}
            for _p in _pos:
                _u, _v, _z, _w2 = _interp[_p]
                _dc[_p] = (_sm.fdiv(_sm.f2b(_u), _sm.f2b(_z)),
                           _sm.fdiv(_sm.f2b(_v), _sm.f2b(_z)))
            _wf = _sm.i2f(4, True)              # mip0 w=h=4 -> 4.0
            _hf = _sm.i2f(4, True)
            _cst = 0xC3000000                    # -128.0 (linear 8.8)
            _K16 = 0x37800080                    # 1/65535 (UNORM finish)
            exp_img = []
            for w in range(CW * CH):
                _px, _py = w % CW, w // CW
                if (_px, _py) not in _gp:
                    exp_img.append(clr_w)
                    continue
                _qx, _qy = _px & ~1, _py & ~1
                _li = (_px & 1) + 2 * (_py & 1)
                _vc = []
                for _k in range(4):
                    _lx = _qx + (_k & 1)
                    _ly = _qy + (_k >> 1)
                    _vc.append(_dc[(_lx, _ly)])
                _ax = _sm.fmul(_sm.fsub(_vc[_li | 1][0],
                                        _vc[_li & ~1][0]), _wf)
                _bx = _sm.fmul(_sm.fsub(_vc[_li | 1][1],
                                        _vc[_li & ~1][1]), _hf)
                _ay = _sm.fmul(_sm.fsub(_vc[_li | 2][0],
                                        _vc[_li & ~2][0]), _wf)
                _by = _sm.fmul(_sm.fsub(_vc[_li | 2][1],
                                        _vc[_li & ~2][1]), _hf)
                _dx2 = _sm.ffma(_bx, _bx, _sm.fmul(_ax, _ax))
                _dy2 = _sm.ffma(_by, _by, _sm.fmul(_ay, _ay))
                _rho2 = _sm.fp_minmax(_dx2, _dy2, True)
                _lg = _sm.sfu_tables.sfu_eval(30,
                                              [[_rho2, 0, 0, 0]])[0]
                _lam = _sm.fmul(_lg, 0x3F000000)
                _le = _sm.s32(_sm.f2i(_sm.ffma(_lam, 0x41800000, 0),
                                      False, 'RDN'))
                _le = min(max(_le, 0), 64)
                _m0 = min(_le >> 4, 2)
                _m1 = min(_m0 + 1, 2)
                _fw = (_le & 0xF) << 4
                _tril = _m1 != _m0
                _ub, _vb = _dc[(_px, _py)]
                _acc = [[0] * 4, [0] * 4]
                for _slot, _m in (((0, _m0), (1, _m1)) if _tril
                                  else ((0, _m0),)):
                    _wm = MIP_DIM[_m]
                    _hm = MIP_DIM[_m]
                    _su = _sm.s32(_sm.f2i(
                        _sm.ffma(_ub, _sm.i2f(_wm << 8, True), _cst),
                        False, 'RDN'))
                    _sv = _sm.s32(_sm.f2i(
                        _sm.ffma(_vb, _sm.i2f(_hm << 8, True), _cst),
                        False, 'RDN'))
                    _iu, _fu = _su >> 8, _su & 0xFF
                    _iv, _fv = _sv >> 8, _sv & 0xFF
                    for _e0, _e1, _wu, _wv in (
                            (_iu, _iv, 256 - _fu, 256 - _fv),
                            (_iu + 1, _iv, _fu, 256 - _fv),
                            (_iu, _iv + 1, 256 - _fu, _fv),
                            (_iu + 1, _iv + 1, _fu, _fv)):
                        _cu = _e0 % _wm          # REPEAT (m=0)
                        _cv = _e1 % _hm
                        _tw = _mtel(_m, _cu, _cv)
                        _gw = _wu * _wv
                        for _c in range(4):
                            _acc[_slot][_c] += _gw * \
                                ((_tw >> (8 * _c)) & 0xFF) * 0x101
                _wb = 0
                for _c in range(4):
                    _r0 = (0xFFFF if _acc[0][_c] + 0x8000 >= 0x100000000
                           else (_acc[0][_c] + 0x8000) >> 16)
                    if _tril:
                        _r1 = (0xFFFF if _acc[1][_c] + 0x8000
                               >= 0x100000000
                               else (_acc[1][_c] + 0x8000) >> 16)
                        _rr = (_r0 * (256 - _fw) + _r1 * _fw + 128) >> 8
                    else:
                        _rr = _r0
                    _wbb = _sm.fmul(_sm.i2f(_rr, True), _K16)
                    _wb |= cl_f32_u8(_wbb) << (8 * _c)
                exp_img.append(_wb)
        elif is_pcoord:
            # lgpt PointCoord: per-fragment gl_PointCoord {s,t} ->
            # o_color=vec4(s,t,0,1) -> UNORM8.  gfx_pcoord_pixels mirrors
            # the RTL FMADD(I2F(num),K,0.5) bit-exactly and resolves
            # overlapping point squares last-drawn-wins.
            _gp = gfx_pcoord_pixels(PTS, LGP_S, SC, CW, CH)
            exp_img = [_gp.get((w % CW, w // CW), clr_w)
                       for w in range(CW * CH)]
        elif is_msaa:
            # MSAA resolved colour: per dst pixel, box-average the N
            # stored samples — a covered sample holds the flat frag
            # colour out_w, an uncovered one the clear clr_w (render-
            # pass loadOp=CLEAR leaves clr_w in every sample).  This is
            # the resolve-to-1x readback model; per-sample shading /
            # interpolation is a later stage (Stage E).
            _ns = 1 << msaa_ns
            if is_xclr:
                # vkCmdClearColorImage (xfer CLEARI) runs after
                # EndRenderPass and rewrites EVERY sample plane to the
                # same packed texel; the resolve box-average of N
                # identical samples is that texel — a uniform readback
                # that fails if any sample plane was left behind.
                _tb = img_clear_texel(model, img_fmt_id(model, 37),
                                      [F32_H, F32_Q, F32_TQ, F32_ONE])
                _xw = int.from_bytes(_tb, 'little')
                exp_img = [_xw] * (CW * CH)
            else:
                # alphaToCoverage: AND the frag-alpha sample mask into
                # coverage.  frag alpha = COL[3] — the FS-output alpha
                # (for is_blend the src colour's alpha), matching RTL's
                # res_q[3]/mp_res_q[63:32] latched at S_ROP_R2.  _a2cm is
                # 0xF (no-op) when a2c is off.
                _a2cm = _a2c_mask(COL[3], _ns) if is_a2c else 0xF
                exp_img = []
                for w in range(CW * CH):
                    _px, _py = w % CW, w // CW
                    _mk = mcov.get((_px, _py), 0) & _a2cm
                    _sw = [out_w if (_mk >> _s) & 1 else clr_w
                           for _s in range(_ns)]
                    exp_img.append(msaa_resolve_px(_sw, msaa_ns))
        else:
            # is_stdf/is_stf: a depth-NEVER or stencil-compare fail sets
            # help_q -> the fragment is discarded before the colour write
            # (the matching stencil op still updates the stencil byte) ->
            # the whole colour attachment stays at clr_w.
            exp_img = [out_w if (w % CW, w // CW) in cov and
                       not (is_stdf or is_stf or
                            (is_kill and
                             ((((w % CW) >> 3) + ((w // CW) >> 3)) & 1)) or
                            (is_killfn and ((w % CW) & 1)))
                       else clr_w
                       for w in range(CW * CH)]
        # depth oracle: dpair covered px store the winning tri's depth —
        # the session's z_near/z_far.  Uncovered keeps the dp_clear value.
        # is_dne/is_dnever (NOTEQUAL/NEVER-on) reject every fragment ->
        # clear depth everywhere.  Write-only is_depth stores 0.0
        # covered / 0.5f.
        _dp_win = dp_z_near if dp_red_wins else dp_z_far
        if is_dbias:
            # constantFactor*r (r=1.0f D32) + 0 slope, unclamped ->
            # frag depth = z + 0.25f (exact in f32 and any fixed width)
            _dp_win = _f32(_f32(_dp_win) + _f32(0.25))
        _dp_rejall = is_dne or is_dnever
        exp_depth = ([f32b(dp_clear) for _ in range(CW * CH)]
                     if is_dw0 else
                     [(f32b(_dp_win) if (w % CW, w // CW) in cov
                       else f32b(dp_clear))
                      for w in range(CW * CH)]
                     if is_dpair and not _dp_rejall else
                     [f32b(dp_clear) for _ in range(CW * CH)]
                     if _dp_rejall else
                     [0x00000000 if (w % CW, w // CW) in cov
                      else 0x3F000000 for w in range(CW * CH)]
                     if is_depth else None)
        # stencil oracle: the D24S8 readback (depth aspect, single plane)
        # returns the packed {stencil[31:24], depth_unorm24[23:0]} word.
        # This session uses compareOp=ALWAYS + passOp=REPLACE(ref=0x5A) so
        # every covered fragment takes the pass branch -> stencil=0x5A and
        # depth=f_f32_u24(zc_w)=u24(0.0)=0; uncovered keeps the CLEAR
        # {stencil=0, depth=u24(0.5)=0x800000}.  -> 0x5A000000 / 0x00800000.
        exp_ds = None
        if is_stencil:
            # _stn_clr = the stencil byte the CLEAR leaves in uncovered
            # pixels (0 for every session but is_stclr, which clears 0x33).
            _stn_clr = 0x33 if is_stclr else 0
            if is_stdf:
                # depthFailOp=REPLACE(ref 0xA5) under depthCompareOp=NEVER:
                # stencil compare ALWAYS passes, depth always fails -> the
                # S_DZ_C2 depthFail branch writes ref to stencil; depth is
                # never written so it stays at the CLEAR u24(0.5)=0x800000
                # for BOTH covered and uncovered pixels.
                _stn_cov = 0xA5
                _d_cov = cl_f32_u24(f32b(0.5))   # depth stays at CLEAR
                _d_clr = cl_f32_u24(f32b(0.5))
            elif is_stf:
                # failOp=REPLACE(ref 0xC3): stencil compareOp=EQUAL vs the
                # cleared 0 fails -> S_DZ_C2 stencil-fail branch writes ref
                # and short-circuits before depth -> depth stays CLEAR too.
                _stn_cov = 0xC3
                _d_cov = cl_f32_u24(f32b(0.5))   # depth stays at CLEAR
                _d_clr = cl_f32_u24(f32b(0.5))
            elif is_stinv:
                # passOp=INVERT: f_sop ~oldb on the cleared stencil 0 ->
                # 0xFF; normal pass branch also writes frag depth 0.0.
                _stn_cov = 0xFF
                _d_cov = cl_f32_u24(f32b(0.0))   # covered frag depth 0.0
                _d_clr = cl_f32_u24(f32b(0.5))   # CLEAR depth 0.5 -> u24
            elif is_stclr:
                # NONZERO clear 0x33 + compareOp=EQUAL ref 0x33 passes ->
                # passOp=INCR_SAT turns 0x33->0x34; depth-ALWAYS writes
                # frag depth 0.0.  Uncovered keeps {0x33, u24(0.5)}.
                _stn_cov = 0x34
                _d_cov = cl_f32_u24(f32b(0.0))   # covered frag depth 0.0
                _d_clr = cl_f32_u24(f32b(0.5))   # CLEAR depth 0.5 -> u24
            elif is_stmsk:
                # writeMask=0xF0, compareMask=0xFF, passOp=REPLACE ref=0xFF:
                # f_sop (oldb&~mask)|(n&mask) on cleared 0 -> only the high
                # nibble takes ref -> 0xF0 (a 0xFF mask would give 0xFF).
                _stn_cov = 0xF0
                _d_cov = cl_f32_u24(f32b(0.0))   # covered frag depth 0.0
                _d_clr = cl_f32_u24(f32b(0.5))   # CLEAR depth 0.5 -> u24
            else:
                _stn_cov = 0x5A
                _d_cov = cl_f32_u24(f32b(0.0))   # covered frag depth 0.0
                _d_clr = cl_f32_u24(f32b(0.5))   # CLEAR depth 0.5 -> u24
            exp_ds = [((_stn_cov << 24) | _d_cov)
                      if (w % CW, w // CW) in cov
                      else ((_stn_clr << 24) | _d_clr)
                      for w in range(CW * CH)]
        # evidence: ascii-art coverage map + a few sampled rows go to
        # the gen log (and doc['steps'])
        art = []
        for y in range(0, CH, 4):
            row = ''.join('#' if (x, y) in cov else '.'
                          for x in range(0, CW, 2))
            art.append(row)
        print('%s coverage (%d px covered, 4x2 decimated):' % (gfx, len(cov)))
        for row in art:
            print('  ' + row)
        note('triangle coverage %d/4096 px; art decimated 4x2'
             % len(cov))

        def _att8(ik, vk, mk, rk, rmk):
            # one colour-attachment resource quintuple -> the 7
            # creation/bind commands, mirroring the img4/view4/imem4/
            # rb5 block exactly (format 37 RGBA8, usage 0x11, aspectMask=1,
            # imem 0x10000/type0, rb 0x4000/type1).  Used for mrt8 att4..7.
            return [
                ('vkAllocateMemory', dict(
                    device=X['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=0x10000,
                                     memoryTypeIndex=0, pNext=[]),
                    pMemory=X[mk])),
                ('vkCreateImage', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkImageCreateInfo',
                        flags=0, imageType=1, format=37,
                        extent=st('VkExtent3D', width=CW, height=CH,
                                  depth=1),
                        mipLevels=1, arrayLayers=1, samples=1, tiling=0,
                        usage=0x11, sharingMode=0, queueFamilyIndexCount=0,
                        pQueueFamilyIndices=[], initialLayout=0),
                    pImage=X[ik])),
                ('vkBindImageMemory', dict(
                    device=X['dev'], image=X[ik], memory=X[mk],
                    memoryOffset=0)),
                ('vkCreateImageView', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkImageViewCreateInfo',
                        flags=0, image=X[ik], viewType=1, format=37,
                        components=st('VkComponentMapping',
                                      r=0, g=0, b=0, a=0),
                        subresourceRange=st('VkImageSubresourceRange',
                                            aspectMask=1, baseMipLevel=0,
                                            levelCount=1, baseArrayLayer=0,
                                            layerCount=1)),
                    pView=X[vk])),
                ('vkAllocateMemory', dict(
                    device=X['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=0x4000,
                                     memoryTypeIndex=1, pNext=[]),
                    pMemory=X[rmk])),
                ('vkCreateBuffer', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=0x4000,
                                   usage=0x2, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=X[rk])),
                ('vkBindBufferMemory', dict(
                    device=X['dev'], buffer=X[rk], memory=X[rmk],
                    memoryOffset=0)),
            ]

        def _att8_rb(ik, rk):
            # one attachment's readback: colour-aspect image barrier +
            # CopyImageToBuffer into its rb buffer — same shape as the
            # img2->rb3 / img4->rb5 blocks.  Used for mrt8 att4..7.
            return [
                ('vkCmdPipelineBarrier', dict(
                    commandBuffer=X['cb'],
                    srcStageMask=0x400, dstStageMask=0x1000,
                    dependencyFlags=0,
                    memoryBarrierCount=0, pMemoryBarriers=[],
                    bufferMemoryBarrierCount=0, pBufferMemoryBarriers=[],
                    imageMemoryBarrierCount=1,
                    pImageMemoryBarriers=[st('VkImageMemoryBarrier',
                        srcAccessMask=0x400, dstAccessMask=0x1000,
                        oldLayout=5, newLayout=5,
                        srcQueueFamilyIndex=0xFFFFFFFF,
                        dstQueueFamilyIndex=0xFFFFFFFF,
                        image=X[ik],
                        subresourceRange=st('VkImageSubresourceRange',
                                            aspectMask=1, baseMipLevel=0,
                                            levelCount=1, baseArrayLayer=0,
                                            layerCount=1))])),
                ('vkCmdCopyImageToBuffer', dict(
                    commandBuffer=X['cb'],
                    srcImage=X[ik], srcImageLayout=5,
                    dstBuffer=X[rk], regionCount=1,
                    pRegions=[st('VkBufferImageCopy',
                        bufferOffset=0, bufferRowLength=0,
                        bufferImageHeight=0,
                        imageSubresource=st('VkImageSubresourceLayers',
                                            aspectMask=1, mipLevel=0,
                                            baseArrayLayer=0, layerCount=1),
                        imageOffset=st('VkOffset3D', x=0, y=0, z=0),
                        imageExtent=st('VkExtent3D', width=CW, height=CH,
                                       depth=1))])),
            ]

        def _att8_td(rk, rmk, vk, ik, mk):
            # one attachment's teardown: rb buffer+mem, image view,
            # image+imem — same shape/order as the rb5/view4/img4 block.
            # Used for mrt8 att4..7.
            return [
                ('vkDestroyBuffer', dict(device=X['dev'], buffer=X[rk])),
                ('vkFreeMemory', dict(device=X['dev'], memory=X[rmk])),
                ('vkDestroyImageView', dict(device=X['dev'],
                                            imageView=X[vk])),
                ('vkDestroyImage', dict(device=X['dev'], image=X[ik])),
                ('vkFreeMemory', dict(device=X['dev'], memory=X[mk])),
            ]

        seg_a1 = [
            ('vkCreateInstance', dict(pInstance=X['inst'])),
            ('vkEnumeratePhysicalDevices', dict(
                instance=X['inst'], pPhysicalDeviceCount=1,
                pPhysicalDevices=[X['pd']])),
            ('vkCreateDevice', dict(
                physicalDevice=X['pd'],
                pCreateInfo=st(
                    'VkDeviceCreateInfo', queueCreateInfoCount=1,
                    pQueueCreateInfos=[st(
                        'VkDeviceQueueCreateInfo', queueFamilyIndex=0,
                        queueCount=1, pQueuePriorities=[0x3F800000])],
                    pEnabledFeatures=None, enabledExtensionCount=0,
                    ppEnabledExtensionNames=[], enabledLayerCount=0,
                    ppEnabledLayerNames=[]),
                pDevice=X['dev'])),
            ('vkGetDeviceQueue', dict(
                device=X['dev'], queueFamilyIndex=0, queueIndex=0,
                pQueue=X['queue'])),
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x10000,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=X['imem'])),
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x1000,
                                 memoryTypeIndex=1, pNext=[]),
                pMemory=X['vmem'])),
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=rb_bytes,
                                 memoryTypeIndex=1, pNext=[]),
                pMemory=X['rmem'])),
            ('vkCreateImage', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageCreateInfo',
                    flags=0, imageType=1,
                    format=(9 if is_r8un else 16 if is_rg8un else
                        97 if is_rgba16f else
                        41 if is_rgba8uint else
                        100 if is_r32f else 98 if is_r32u else
                        ((50 if is_bgra else 43) if is_srgb
                        else (44 if is_bgra else 37))),
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1),
                    mipLevels=1, arrayLayers=1,
                    samples=(1 << msaa_ns) if is_msaa else 1, tiling=0,
                    usage=0x11, sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[], initialLayout=0),
                pImage=X['img'])),
            ('vkBindImageMemory', dict(
                device=X['dev'], image=X['img'], memory=X['imem'],
                memoryOffset=0)),
            ('vkCreateImageView', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageViewCreateInfo',
                    flags=0, image=X['img'], viewType=1,
                    format=(9 if is_r8un else 16 if is_rg8un else
                        97 if is_rgba16f else
                        41 if is_rgba8uint else
                        100 if is_r32f else 98 if is_r32u else
                        ((50 if is_bgra else 43) if is_srgb
                        else (44 if is_bgra else 37))),
                    components=st('VkComponentMapping',
                                  r=0, g=0, b=0, a=0),
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1)),
                pView=X['view'])),
        ] + ([
            # msaa resolve target: a 1x colour image, same format and
            # extent as the MSAA attachment.  vkCmdResolveImage averages
            # the MSAA sample planes into it; the readback then copies
            # this image instead of the MSAA source.
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x10000,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=X['rimem'])),
            ('vkCreateImage', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageCreateInfo',
                    flags=0, imageType=1,
                    format=(9 if is_r8un else 16 if is_rg8un else
                        97 if is_rgba16f else
                        41 if is_rgba8uint else
                        100 if is_r32f else 98 if is_r32u else
                        ((50 if is_bgra else 43) if is_srgb
                        else (44 if is_bgra else 37))),
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1),
                    mipLevels=1, arrayLayers=1, samples=1, tiling=0,
                    usage=0x3, sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[], initialLayout=0),
                pImage=X['rimg'])),
            ('vkBindImageMemory', dict(
                device=X['dev'], image=X['rimg'], memory=X['rimem'],
                memoryOffset=0)),
            ('vkCreateImageView', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageViewCreateInfo',
                    flags=0, image=X['rimg'], viewType=1,
                    format=(9 if is_r8un else 16 if is_rg8un else
                        97 if is_rgba16f else
                        41 if is_rgba8uint else
                        100 if is_r32f else 98 if is_r32u else
                        ((50 if is_bgra else 43) if is_srgb
                        else (44 if is_bgra else 37))),
                    components=st('VkComponentMapping',
                                  r=0, g=0, b=0, a=0),
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1)),
                pView=X['rview'])),
        ] if is_msaa else []) + ([
            # msaa i2i copy destination: a second multisampled image,
            # same format/extent/samples as the attachment, TRANSFER
            # src+dst usage (copy writes it, resolve reads it).  No
            # image view — it is never sampled.  Memory is zero-init
            # like rimem: an incomplete copy leaves stale planes that
            # the resolve exposes.
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x10000,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=X['ximem'])),
            ('vkCreateImage', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageCreateInfo',
                    flags=0, imageType=1,
                    format=(9 if is_r8un else 16 if is_rg8un else
                        97 if is_rgba16f else
                        41 if is_rgba8uint else
                        100 if is_r32f else 98 if is_r32u else
                        ((50 if is_bgra else 43) if is_srgb
                        else (44 if is_bgra else 37))),
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1),
                    mipLevels=1, arrayLayers=1,
                    samples=(1 << msaa_ns), tiling=0,
                    usage=0x3, sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[], initialLayout=0),
                pImage=X['ximg'])),
            ('vkBindImageMemory', dict(
                device=X['dev'], image=X['ximg'], memory=X['ximem'],
                memoryOffset=0)),
        ] if is_xcpy else []) + ([
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x4000,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=X['dmem'])),
            ('vkCreateImage', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageCreateInfo',
                    flags=0, imageType=1,
                    format=(124 if is_d16 else (129 if is_stencil else 126)),
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1),
                    mipLevels=1, arrayLayers=1, samples=1, tiling=0,
                    usage=0x21, sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[], initialLayout=0),
                pImage=X['dimg'])),
            ('vkBindImageMemory', dict(
                device=X['dev'], image=X['dimg'], memory=X['dmem'],
                memoryOffset=0)),
            ('vkCreateImageView', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageViewCreateInfo',
                    flags=0, image=X['dimg'], viewType=1,
                    format=(124 if is_d16 else (129 if is_stencil else 126)),
                    components=st('VkComponentMapping',
                                  r=0, g=0, b=0, a=0),
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=2, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1)),
                pView=X['dview'])),
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x4000,
                                 memoryTypeIndex=1, pNext=[]),
                pMemory=X['rb2mem'])),
            ('vkCreateBuffer', dict(
                device=X['dev'],
                pCreateInfo=st('VkBufferCreateInfo', size=0x4000,
                               usage=0x2, sharingMode=0,
                               queueFamilyIndexCount=0,
                               pQueueFamilyIndices=[]),
                pBuffer=X['rb2'])),
            ('vkBindBufferMemory', dict(
                device=X['dev'], buffer=X['rb2'], memory=X['rb2mem'],
                memoryOffset=0)),
        ] if is_ds else []) + ([
            # mrt second colour attachment: img2/view2/imem2 mirror the
            # primary colour image (format 37 RGBA8, usage 0x11,
            # aspectMask=1 colour) and rb3/rb3mem mirror the readback
            # buffer.  imem2 is 0x10000 like imem (device image memory
            # is generously sized); rb3mem is 0x4000 like rmem/rb2mem.
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x10000,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=X['imem2'])),
            ('vkCreateImage', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageCreateInfo',
                    flags=0, imageType=1, format=37,
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1),
                    mipLevels=1, arrayLayers=1, samples=1, tiling=0,
                    usage=0x11, sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[], initialLayout=0),
                pImage=X['img2'])),
            ('vkBindImageMemory', dict(
                device=X['dev'], image=X['img2'], memory=X['imem2'],
                memoryOffset=0)),
            ('vkCreateImageView', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageViewCreateInfo',
                    flags=0, image=X['img2'], viewType=1, format=37,
                    components=st('VkComponentMapping',
                                  r=0, g=0, b=0, a=0),
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1)),
                pView=X['view2'])),
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x4000,
                                 memoryTypeIndex=1, pNext=[]),
                pMemory=X['rb3mem'])),
            ('vkCreateBuffer', dict(
                device=X['dev'],
                pCreateInfo=st('VkBufferCreateInfo', size=0x4000,
                               usage=0x2, sharingMode=0,
                               queueFamilyIndexCount=0,
                               pQueueFamilyIndices=[]),
                pBuffer=X['rb3'])),
            ('vkBindBufferMemory', dict(
                device=X['dev'], buffer=X['rb3'], memory=X['rb3mem'],
                memoryOffset=0)),
        ] if is_mrt else []) + ([
            # mrt3 third colour attachment: img3/view3/imem3 mirror img2
            # (format 37 RGBA8, usage 0x11, aspectMask=1) and rb4/rb4mem
            # mirror rb3.  RES_BLOB0 +10/+11 (imem3/rb4mem) — +8/+9 are
            # the general-path ms/dl reservations, +16/+17/+24 special.
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x10000,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=X['imem3'])),
            ('vkCreateImage', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageCreateInfo',
                    flags=0, imageType=1, format=37,
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1),
                    mipLevels=1, arrayLayers=1, samples=1, tiling=0,
                    usage=0x11, sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[], initialLayout=0),
                pImage=X['img3'])),
            ('vkBindImageMemory', dict(
                device=X['dev'], image=X['img3'], memory=X['imem3'],
                memoryOffset=0)),
            ('vkCreateImageView', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageViewCreateInfo',
                    flags=0, image=X['img3'], viewType=1, format=37,
                    components=st('VkComponentMapping',
                                  r=0, g=0, b=0, a=0),
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1)),
                pView=X['view3'])),
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x4000,
                                 memoryTypeIndex=1, pNext=[]),
                pMemory=X['rb4mem'])),
            ('vkCreateBuffer', dict(
                device=X['dev'],
                pCreateInfo=st('VkBufferCreateInfo', size=0x4000,
                               usage=0x2, sharingMode=0,
                               queueFamilyIndexCount=0,
                               pQueueFamilyIndices=[]),
                pBuffer=X['rb4'])),
            ('vkBindBufferMemory', dict(
                device=X['dev'], buffer=X['rb4'], memory=X['rb4mem'],
                memoryOffset=0)),
        ] if is_mrt3 else []) + ([
            # mrt4 fourth colour attachment: img4/view4/imem4 mirror img3
            # and rb5/rb5mem mirror rb4.  RES_BLOB0 +12/+13 (imem4/rb5mem)
            # — last free pair before the +16/+17/+24 special slots.
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x10000,
                                 memoryTypeIndex=0, pNext=[]),
                pMemory=X['imem4'])),
            ('vkCreateImage', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageCreateInfo',
                    flags=0, imageType=1, format=37,
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1),
                    mipLevels=1, arrayLayers=1, samples=1, tiling=0,
                    usage=0x11, sharingMode=0, queueFamilyIndexCount=0,
                    pQueueFamilyIndices=[], initialLayout=0),
                pImage=X['img4'])),
            ('vkBindImageMemory', dict(
                device=X['dev'], image=X['img4'], memory=X['imem4'],
                memoryOffset=0)),
            ('vkCreateImageView', dict(
                device=X['dev'],
                pCreateInfo=st('VkImageViewCreateInfo',
                    flags=0, image=X['img4'], viewType=1, format=37,
                    components=st('VkComponentMapping',
                                  r=0, g=0, b=0, a=0),
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1)),
                pView=X['view4'])),
            ('vkAllocateMemory', dict(
                device=X['dev'],
                pAllocateInfo=st('VkMemoryAllocateInfo',
                                 allocationSize=0x4000,
                                 memoryTypeIndex=1, pNext=[]),
                pMemory=X['rb5mem'])),
            ('vkCreateBuffer', dict(
                device=X['dev'],
                pCreateInfo=st('VkBufferCreateInfo', size=0x4000,
                               usage=0x2, sharingMode=0,
                               queueFamilyIndexCount=0,
                               pQueueFamilyIndices=[]),
                pBuffer=X['rb5'])),
            ('vkBindBufferMemory', dict(
                device=X['dev'], buffer=X['rb5'], memory=X['rb5mem'],
                memoryOffset=0)),
        ] if is_mrt4 else []) + (
            _att8('img5', 'view5', 'imem5', 'rb6', 'rb6mem') +
            _att8('img6', 'view6', 'imem6', 'rb7', 'rb7mem') +
            _att8('img7', 'view7', 'imem7', 'rb8', 'rb8mem') +
            _att8('img8', 'view8', 'imem8', 'rb9', 'rb9mem')
            if is_mrt8 else []) + [
            ('vkCreateRenderPass', dict(
                device=X['dev'],
                pCreateInfo=st('VkRenderPassCreateInfo',
                    flags=0,
                    attachmentCount=(n_col
                                     + (1 if is_ds else 0)),
                    pAttachments=[st('VkAttachmentDescription',
                        flags=0, format=(9 if is_r8un else 16 if is_rg8un else
                        97 if is_rgba16f else
                        41 if is_rgba8uint else
                        100 if is_r32f else 98 if is_r32u else
                        ((50 if is_bgra else 43) if is_srgb
                        else (44 if is_bgra else 37))),
                        # msaa: the primary colour attachment is the only
                        # multisampled one; mrt/depth attachments stay 1x.
                        samples=(1 << msaa_ns) if is_msaa else 1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5)] + ([
                        st('VkAttachmentDescription',
                        flags=0, format=37, samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5)]
                        if is_mrt else []) + ([
                        st('VkAttachmentDescription',
                        flags=0, format=37, samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5)]
                        if is_mrt3 else []) + ([
                        st('VkAttachmentDescription',
                        flags=0, format=37, samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5)]
                        if is_mrt4 else []) + ([
                        st('VkAttachmentDescription',
                        flags=0, format=37, samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5),
                        st('VkAttachmentDescription',
                        flags=0, format=37, samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5),
                        st('VkAttachmentDescription',
                        flags=0, format=37, samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5),
                        st('VkAttachmentDescription',
                        flags=0, format=37, samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=2, stencilStoreOp=2,
                        initialLayout=0, finalLayout=5)]
                        if is_mrt8 else []) + ([
                        # depth (126) or depth-stencil D24S8 (129): the
                        # stencil load/store ops are only meaningful on the
                        # packed format — CLEAR the stencil plane and STORE
                        # it so the S_DZ_C2 pass/fail/dfail update commits.
                        st('VkAttachmentDescription',
                        flags=0, format=(124 if is_d16 else (129 if is_stencil else 126)),
                        samples=1,
                        loadOp=1, storeOp=0,
                        stencilLoadOp=(1 if is_stencil else 2),
                        stencilStoreOp=(1 if is_stencil else 2),
                        initialLayout=0, finalLayout=5)]
                        if is_ds else []),
                    subpassCount=(2 if is_ms else 1),
                    pSubpasses=[st('VkSubpassDescription',
                        flags=0, pipelineBindPoint=0,
                        inputAttachmentCount=0, pInputAttachments=[],
                        colorAttachmentCount=n_col,
                        pColorAttachments=[st('VkAttachmentReference',
                                              attachment=0, layout=5)] + ([
                            st('VkAttachmentReference',
                               attachment=1, layout=5)]
                            if is_mrt else []) + ([
                            st('VkAttachmentReference',
                               attachment=2, layout=5)]
                            if is_mrt3 else []) + ([
                            st('VkAttachmentReference',
                               attachment=3, layout=5)]
                            if is_mrt4 else []) + ([
                            st('VkAttachmentReference',
                               attachment=4, layout=5),
                            st('VkAttachmentReference',
                               attachment=5, layout=5),
                            st('VkAttachmentReference',
                               attachment=6, layout=5),
                            st('VkAttachmentReference',
                               attachment=7, layout=5)]
                            if is_mrt8 else []),
                        pResolveAttachments=[],
                        pDepthStencilAttachment=(
                            st('VkAttachmentReference',
                               attachment=n_col,
                               layout=5)
                            if is_ds else None),
                        preserveAttachmentCount=0,
                        pPreserveAttachments=[])] + ([
                        # msub second subpass — identical colour-only
                        # description (is_ms excludes ds/mrt so the refs
                        # are just attachment 0); both subpasses target
                        # the same colour attachment so the draw in
                        # subpass 1 composites onto the subpass-0 clear.
                        st('VkSubpassDescription',
                           flags=0, pipelineBindPoint=0,
                           inputAttachmentCount=0, pInputAttachments=[],
                           colorAttachmentCount=n_col,
                           pColorAttachments=[st('VkAttachmentReference',
                                                 attachment=0, layout=5)],
                           pResolveAttachments=[],
                           pDepthStencilAttachment=None,
                           preserveAttachmentCount=0,
                           pPreserveAttachments=[])]
                        if is_ms else []),
                    dependencyCount=0, pDependencies=[]),
                pRenderPass=X['rp'])),
            ('vkCreateFramebuffer', dict(
                device=X['dev'],
                pCreateInfo=st('VkFramebufferCreateInfo',
                    flags=0, renderPass=X['rp'],
                    attachmentCount=(n_col
                                     + (1 if is_ds else 0)),
                    pAttachments=[X['view']] + ([X['view2']]
                                                if is_mrt else []) + (
                                                [X['view3']]
                                                if is_mrt3 else []) + (
                                                [X['view4']]
                                                if is_mrt4 else []) + (
                                                [X['view5'], X['view6'],
                                                 X['view7'], X['view8']]
                                                if is_mrt8 else []) + (
                                                [X['dview']]
                                                if is_ds else []),
                    width=CW, height=CH, layers=1),
                pFramebuffer=X['fb'])),
            ('vkCreateShaderModule', dict(
                device=X['dev'],
                pCreateInfo=st('VkShaderModuleCreateInfo',
                               codeSize=len(vs_spv) * 4,
                               pCode=vs_spv),
                pShaderModule=X['sm_vs'])),
            ('vkCreateShaderModule', dict(
                device=X['dev'],
                pCreateInfo=st('VkShaderModuleCreateInfo',
                               codeSize=len(fs_spv) * 4,
                               pCode=fs_spv),
                pShaderModule=X['sm_fs'])),
        ] + ([
            ('vkCreateDescriptorSetLayout', dict(
                device=X['dev'],
                pCreateInfo=st('VkDescriptorSetLayoutCreateInfo',
                    flags=0, bindingCount=1,
                    pBindings=[st('VkDescriptorSetLayoutBinding',
                        binding=0,
                        descriptorType=1 if is_tex else fs_buffer_type,
                        descriptorCount=2 if is_fsubocopy else 1,
                        stageFlags=0x01 if is_vtex else 0x10,
                        pImmutableSamplers=[])]),
                pSetLayout=X['dsl'])),
        ] if (has_fs_buffer or is_tex) else []) + [
            ('vkCreatePipelineLayout', dict(
                device=X['dev'],
                pCreateInfo=st('VkPipelineLayoutCreateInfo',
                    flags=0,
                    setLayoutCount=1 if (has_fs_buffer or is_tex) else 0,
                    pSetLayouts=[X['dsl']] if (has_fs_buffer or is_tex)
                    else [],
                    pushConstantRangeCount=(1 if is_gpush else 0),
                    pPushConstantRanges=(
                        [st('VkPushConstantRange',
                            stageFlags=0x11, offset=0, size=16)]
                        if is_gpush else [])),
                pPipelineLayout=X['pl'])),
            ('vkCreateGraphicsPipelines', dict(
                device=X['dev'], pipelineCache=0, createInfoCount=1,
                pCreateInfos=[st('VkGraphicsPipelineCreateInfo',
                    flags=0, stageCount=2,
                    pStages=[
                        st('VkPipelineShaderStageCreateInfo',
                           flags=0, stage=1, module=X['sm_vs'],
                           pName='main', pSpecializationInfo=None),
                        st('VkPipelineShaderStageCreateInfo',
                           flags=0, stage=0x10, module=X['sm_fs'],
                           pName='main', pSpecializationInfo=None)],
                    pVertexInputState=st(
                        'VkPipelineVertexInputStateCreateInfo',
                        flags=0,
                        vertexBindingDescriptionCount=5 if is_wide
                        else 0 if is_vidx else 1,
                        pVertexBindingDescriptions=(
                            [st('VkVertexInputBindingDescription',
                                binding=b, stride=(8 if b < 4 else 16),
                                inputRate=0) for b in range(5)]
                            if is_wide else
                            [] if is_vidx else
                            [st('VkVertexInputBindingDescription',
                                binding=0,
                                stride=2 if is_pts else
                                16 if is_tex else
                                32 if is_dpair or is_deriv2
                                or is_persp or is_dclamplike else 24,
                                inputRate=0)]),
                        vertexAttributeDescriptionCount=(
                            0 if is_vidx else 1 if is_pts else
                            3 if is_deriv2 else 2),
                        pVertexAttributeDescriptions=[] if is_vidx else [
                            st('VkVertexInputAttributeDescription',
                               location=0, binding=0, format=16,
                               offset=0)] if is_pts else [
                            st('VkVertexInputAttributeDescription',
                               location=0, binding=0, format=103,
                               offset=0),
                            st('VkVertexInputAttributeDescription',
                               location=1, binding=0, format=103,
                               offset=8),
                            st('VkVertexInputAttributeDescription',
                               location=2, binding=0, format=109,
                               offset=16)] if is_deriv2 else [
                            st('VkVertexInputAttributeDescription',
                               location=0, binding=0,
                               format=106 if is_dpair or is_persp
                               or is_dclamplike else 103,
                               offset=0),
                            st('VkVertexInputAttributeDescription',
                               location=1,
                               binding=4 if is_wide else 0,
                               format=103 if is_tex else
                               37 if is_vattr8u else
                               41 if is_vattr8uint else
                               42 if is_vattr8sint else
                               91 if is_vattr16u else
                               95 if is_vattr16uint else
                               96 if is_vattr16sint else
                               107 if is_vattr32uint else
                               108 if is_vattr32sint else
                               38 if is_vattr8sn else
                               92 if is_vattr16sn else
                               97 if is_vattr16f else
                               23 if is_vattrrgb8u else
                               16 if is_vattrrg8u else
                               9 if is_vattr8u1 else 109,
                               offset=0 if is_wide else
                               16 if is_dpair or is_persp
                               or is_dclamplike else 8)]),
                    pInputAssemblyState=st(
                        'VkPipelineInputAssemblyStateCreateInfo',
                        flags=0, topology=0 if is_pts else
                        1 if is_line else 2 if is_lstrip else 3,
                        primitiveRestartEnable=0),
                    pTessellationState=None,
                    pViewportState=(
                        st('VkPipelineViewportStateCreateInfo',
                           flags=0, viewportCount=1,
                           pViewports=[st(
                               'VkViewport',
                               x=f32b(VP[0]), y=f32b(VP[1]),
                               width=f32b(VP[2]), height=f32b(VP[3]),
                               minDepth=f32b(VP[4]),
                               maxDepth=f32b(VP[5]))],
                           scissorCount=1,
                           pScissors=[st(
                               'VkRect2D',
                               offset=st('VkOffset2D',
                                         x=SC[0], y=SC[1]),
                               extent=st('VkExtent2D',
                                         width=SC[2],
                                         height=SC[3]))])
                        if is_statvp else None),
                    pRasterizationState=st(
                        'VkPipelineRasterizationStateCreateInfo',
                        flags=0, depthClampEnable=1 if is_dclamp else 0,
                        rasterizerDiscardEnable=1 if is_rdiscard else 0,
                        polygonMode=2 if is_polypnt else
                        1 if is_polyln else 0,
                        cullMode=0 if is_pts else 2, frontFace=0,
                        depthBiasEnable=1 if is_dbias else 0,
                        depthBiasConstantFactor=f32b(0.25 if is_dbias
                                                     else 0.0),
                        depthBiasClamp=f32b(1.0 if is_dbias else 0.0),
                        depthBiasSlopeFactor=f32b(0.0),
                        # sline carries the wide-line width statically on
                        # the create-info (ObjPay w70 -> rd_q.line_width);
                        # every other session keeps the bounded 1.0
                        lineWidth=f32b(5.0) if is_sline else f32b(1.0)),
                    # multisample state — emitted for the a2o session
                    # (alphaToOneEnable) and for msaa (rasterizationSamples
                    # must match the multisampled attachment, else
                    # vkCreateGraphicsPipelines fails compatibility).  Every
                    # other vector keeps pMultisampleState=None (presence=0);
                    # sampleShading/minSampleShading/pSampleMask stay off.
                    # alphaToCoverage rides the a2c session token.
                    pMultisampleState=(
                        st('VkPipelineMultisampleStateCreateInfo',
                           flags=0,
                           rasterizationSamples=(1 << msaa_ns) if is_msaa
                                                else 1,
                           sampleShadingEnable=0,
                           minSampleShading=f32b(0.0), pSampleMask=None,
                           alphaToCoverageEnable=1 if is_a2c else 0,
                           alphaToOneEnable=1 if is_a2o else 0)
                        if (is_a2o or is_a2c or is_msaa) else None),
                    # stencil op select across the session variants — every
                    # field reduces to the original zeros / compareOp=ALWAYS /
                    # reference=0 for non-stencil sessions (byte-identical).
                    # _stf* locals are bound beside the is_st* flags above.
                    pDepthStencilState=(
                        # stencil needs the S_DZ_RD->C2 path, which only
                        # runs when depth_test is on — force it plus an
                        # ALWAYS depth compare so every covered fragment
                        # reaches the stencil pass branch.  front==back so
                        # the result is winding-independent.
                        st('VkPipelineDepthStencilStateCreateInfo',
                           depthTestEnable=(1 if (is_stencil or dp_test_on)
                                            else 0),
                           depthWriteEnable=0 if is_dw0 else 1,
                           depthCompareOp=(0 if is_stdf else
                                          (7 if is_stencil else dp_op)),
                           depthBoundsTestEnable=1 if is_dbnd else 0,
                           stencilTestEnable=1 if is_stencil else 0,
                           front=st('VkStencilOpState',
                                    failOp=_stf_fail, passOp=_stf_pass,
                                    depthFailOp=_stf_dfail,
                                    compareOp=_stf_cmp,
                                    compareMask=_stf_cmask,
                                    writeMask=_stf_wmask,
                                    reference=_stf_ref),
                           back=st('VkStencilOpState',
                                   failOp=_stf_fail, passOp=_stf_pass,
                                   depthFailOp=_stf_dfail,
                                   compareOp=_stf_cmp,
                                   compareMask=_stf_cmask,
                                   writeMask=_stf_wmask,
                                   reference=_stf_ref),
                           minDepthBounds=f32b(0.0),
                           maxDepthBounds=f32b(0.5 if is_dbnd else 1.0))
                        if is_ds else None),
                    pColorBlendState=(
                        st('VkPipelineColorBlendStateCreateInfo',
                           flags=0,
                           logicOpEnable=(1 if (is_lop or is_mrtlop)
                                          else 0),
                           logicOp=(lop_op if is_lop else
                                    6 if is_mrtlop else 0),
                           attachmentCount=(n_col if is_mrtlop else
                                            (2 if is_mrtblend else 1)),
                           pAttachments=(
                               # mrtlop: logicOp XOR on EVERY attachment —
                               # blendEnable=0 (logicOp replaces blend);
                               # n_col identical entries.
                               [st('VkPipelineColorBlendAttachmentState',
                                   blendEnable=0, srcColorBlendFactor=1,
                                   dstColorBlendFactor=0,
                                   colorBlendOp=0, srcAlphaBlendFactor=1,
                                   dstAlphaBlendFactor=0, alphaBlendOp=0,
                                   colorWriteMask=cwm_mask)
                                for _ in range(n_col)]
                               if is_mrtlop else
                               # mrtb: att0 blend DISABLED (raw o0), att1
                               # blend ENABLED SRC_ALPHA/1-SRC_ALPHA —
                               # proves dr_q.blend[at_q] is per-attachment.
                               [st('VkPipelineColorBlendAttachmentState',
                                   blendEnable=0, srcColorBlendFactor=1,
                                   dstColorBlendFactor=0,
                                   colorBlendOp=0, srcAlphaBlendFactor=1,
                                   dstAlphaBlendFactor=0, alphaBlendOp=0,
                                   colorWriteMask=cwm_mask),
                                st('VkPipelineColorBlendAttachmentState',
                                   blendEnable=1, srcColorBlendFactor=6,
                                   dstColorBlendFactor=7,
                                   colorBlendOp=0, srcAlphaBlendFactor=6,
                                   dstAlphaBlendFactor=7, alphaBlendOp=0,
                                   colorWriteMask=cwm_mask)]
                               if is_mrtblend else
                               [st(
                               'VkPipelineColorBlendAttachmentState',
                               blendEnable=0 if is_bloff else 1,
                               srcColorBlendFactor=(bfac[0] if is_bfac
                                                    else 1 if is_bop else 6),
                               dstColorBlendFactor=(bfac[1] if is_bfac
                                                    else 1 if is_bop else 7),
                               colorBlendOp=bop_op if is_bop else 0,
                               srcAlphaBlendFactor=(bfac[2] if is_bfac
                                                    else 1 if is_bop else 6),
                               dstAlphaBlendFactor=(bfac[3] if is_bfac
                                                    else 1 if is_bop else 7),
                               alphaBlendOp=bop_op if is_bop else 0,
                               colorWriteMask=cwm_mask)]),
                           blendConstants=([f32b(_BLC[c]) for c in range(4)]
                                           if is_bfac_const
                                           else [0, 0, 0, 0]))
                        if is_blend or is_lop or is_bop or is_bfac
                        or is_mrtblend or is_mrtlop
                        else None),
                    pDynamicState=(
                        None if is_statvp else
                        st('VkPipelineDynamicStateCreateInfo',
                           flags=0,
                           dynamicStateCount=3 if is_wline else 2,
                           pDynamicStates=([0, 1, 2] if is_wline
                                           else [0, 1]))),
                    layout=X['pl'], renderPass=X['rp'],
                    subpass=(1 if is_ms else 0),
                    basePipelineHandle=0, basePipelineIndex=0)],
                pPipelines=[X['gp']])),
            ('vkCreateBuffer', dict(
                device=X['dev'],
                # 72 B = the 3-vertex triangle sessions; the point
                # sessions size the buffer to their vertex data (an
                # undersized buffer is a robust zero-fetch, not a draw)
                pCreateInfo=st('VkBufferCreateInfo',
                               size=max(72, 4 * len(vb_words))
                               if is_pts or is_dpair or is_deriv2 or is_interlock
                               or is_persp or is_dclamplike else 72,
                               usage=0x80, sharingMode=0,
                               queueFamilyIndexCount=0,
                               pQueueFamilyIndices=[]),
                pBuffer=X['vb'])),
            ('vkBindBufferMemory', dict(
                device=X['dev'], buffer=X['vb'], memory=X['vmem'],
                memoryOffset=0)),
            ('vkCreateBuffer', dict(
                device=X['dev'],
                pCreateInfo=st('VkBufferCreateInfo', size=rb_bytes,
                               usage=0x2, sharingMode=0,
                               queueFamilyIndexCount=0,
                               pQueueFamilyIndices=[]),
                pBuffer=X['rb'])),
            ('vkBindBufferMemory', dict(
                device=X['dev'], buffer=X['rb'], memory=X['rmem'],
                memoryOffset=0)),
            ('vkCreateCommandPool', dict(
                device=X['dev'],
                pCreateInfo=st('VkCommandPoolCreateInfo',
                               queueFamilyIndex=0),
                pCommandPool=X['cp'])),
            ('vkAllocateCommandBuffers', dict(
                device=X['dev'],
                pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                 commandPool=X['cp'], level=0,
                                 commandBufferCount=1),
                pCommandBuffers=[X['cb']])),
        ] + ([
            # secnd: the SECONDARY command buffer — level=1, recorded
            # with inheritanceInfo in seg_a2 and executed via
            # vkCmdExecuteCommands.
            ('vkAllocateCommandBuffers', dict(
                device=X['dev'],
                pAllocateInfo=st('VkCommandBufferAllocateInfo',
                                 commandPool=X['cp'], level=1,
                                 commandBufferCount=1),
                pCommandBuffers=[X['cb2']])),
        ] if is_secnd else []) + [
            ('vkCreateFence', dict(
                device=X['dev'],
                pCreateInfo=st('VkFenceCreateInfo', flags=0),
                pFence=X['fen'])),
        ]
        note("B'' segment A1: device, image+view, rp+fb, modules, "
             'layout, graphics pipeline, vb+rb, cmdpool, fence')
        # vbwide: a second vertex buffer for the binding-4 attribute
        if is_wide:
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=48,
                                   usage=0x80, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=X['vb2'])),
                ('vkBindBufferMemory', dict(
                    device=X['dev'], buffer=X['vb2'], memory=X['vmem'],
                    memoryOffset=0x800)),
            ]
        # G3b-iii F8: the drawind/drawindx operand+index buffer — the
        # indirect operand sits at byte offset 4 (4-mod-8 alignment
        # arm), the drawindx u16 index list at offset 0x20; dindcnt
        # reuses it for both the stride-stepped commands and the count u32
        if is_drawind or is_drawindx or is_dcnt:
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkBufferCreateInfo', size=0x200,
                                   usage=0x100 |
                                   (0x40 if is_drawindx else 0),
                                   sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=X['ib2'])),
                ('vkBindBufferMemory', dict(
                    device=X['dev'], buffer=X['ib2'], memory=X['vmem'],
                    memoryOffset=0xC00)),
            ]
        if has_fs_buffer:
            # The fragment buffer lives in vmem at 0xE00; pool, set and
            # the buffer write follow the buffer's bind
            seg_a1 += [
                ('vkCreateBuffer', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkBufferCreateInfo',
                                   size=272 if is_fsubocopy else fs_buffer_bytes,
                                   usage=0x20 if is_interlock else 0x10, sharingMode=0,
                                   queueFamilyIndexCount=0,
                                   pQueueFamilyIndices=[]),
                    pBuffer=X['ubo'])),
                ('vkBindBufferMemory', dict(
                    device=X['dev'], buffer=X['ubo'], memory=X['vmem'],
                    memoryOffset=0xE00)),
                ('vkCreateDescriptorPool', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkDescriptorPoolCreateInfo',
                                   maxSets=2 if is_fsubocopy else 1,
                                   poolSizeCount=1,
                                   pPoolSizes=[st('VkDescriptorPoolSize',
                                                  type=fs_buffer_type,
                                                  descriptorCount=4
                                                  if is_fsubocopy else 1)]),
                    pDescriptorPool=X['dp'])),
                ('vkAllocateDescriptorSets', dict(
                    device=X['dev'],
                    pAllocateInfo=st('VkDescriptorSetAllocateInfo',
                                     descriptorPool=X['dp'],
                                     descriptorSetCount=2 if is_fsubocopy else 1,
                                     pSetLayouts=[X['dsl']] *
                                     (2 if is_fsubocopy else 1)),
                    pDescriptorSets=[X['ds'], X['ds_src']]
                    if is_fsubocopy else [X['ds']])),
                ('vkUpdateDescriptorSets', dict(
                    device=X['dev'], descriptorWriteCount=1,
                    pDescriptorWrites=[st('VkWriteDescriptorSet',
                        dstSet=X['ds'], dstBinding=0, dstArrayElement=0,
                        descriptorCount=1, descriptorType=fs_buffer_type,
                        pImageInfo=[], pTexelBufferView=[],
                        pBufferInfo=[st('VkDescriptorBufferInfo',
                                        buffer=X['ubo'], offset=0,
                                        range=fs_buffer_bytes)])],
                    descriptorCopyCount=0, pDescriptorCopies=[])),
            ]
            if is_fsubocopy:
                # Both destination elements start red. Only src[0] is
                # green; copy it to dst[1], which the fragment shader reads.
                # Missing copies or wrong source/destination indices stay red.
                seg_a1[-1] = ('vkUpdateDescriptorSets', dict(
                    device=X['dev'], descriptorWriteCount=2,
                    pDescriptorWrites=[
                        st('VkWriteDescriptorSet',
                           dstSet=dset, dstBinding=0, dstArrayElement=0,
                           descriptorCount=2, descriptorType=6,
                           pImageInfo=[], pTexelBufferView=[],
                           pBufferInfo=[
                               st('VkDescriptorBufferInfo', buffer=X['ubo'],
                                  offset=offset, range=16)
                               for offset in offsets])
                        for dset, offsets in ((X['ds'], (0, 0)),
                                              (X['ds_src'], (256, 0)))],
                    descriptorCopyCount=1,
                    pDescriptorCopies=[st('VkCopyDescriptorSet',
                        srcSet=X['ds_src'], srcBinding=0, srcArrayElement=0,
                        dstSet=X['ds'], dstBinding=0, dstArrayElement=1,
                        descriptorCount=1)]))
        if is_tex:
            # 1x1 RGBA8 sampled texture + NEAREST/CLAMP sampler bound as
            # COMBINED_IMAGE_SAMPLER at set0/binding0 (VERTEX for vtex,
            # FRAGMENT for ftex).  Texels are pre-filled through the
            # tmem blob (apw below); uniform colour -> constant vcol.
            seg_a1 += [
                ('vkAllocateMemory', dict(
                    device=X['dev'],
                    pAllocateInfo=st('VkMemoryAllocateInfo',
                                     allocationSize=0x1000,
                                     memoryTypeIndex=0, pNext=[]),
                    pMemory=X['tmem'])),
                ('vkCreateImage', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkImageCreateInfo',
                        flags=0, imageType=1,
                        format=(124 if is_ftexd else
                                97 if is_ftexh else
                                43 if (is_ftexs or is_ftexls) else
                                98 if is_ftexu32 else
                                107 if is_ftexrgba32 else
                                41 if is_ftexfetch else 37),
                        extent=st('VkExtent3D', width=TEX_W, height=TEX_H,
                                  depth=1),
                        mipLevels=(3 if (is_ftexlod or is_ftexi or is_ftexq
                                         or is_ftexpi or is_ftexbias)
                                   else 1),
                        arrayLayers=2 if (is_ftexa or is_ftexary)
                                      else 1,
                        samples=1, tiling=0,
                        usage=0x04, sharingMode=0,
                        queueFamilyIndexCount=0,
                        pQueueFamilyIndices=[], initialLayout=0),
                    pImage=X['timg'])),
                ('vkBindImageMemory', dict(
                    device=X['dev'], image=X['timg'], memory=X['tmem'],
                    memoryOffset=0)),
                ('vkCreateImageView', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkImageViewCreateInfo',
                        flags=0, image=X['timg'],
                        viewType=5 if (is_ftexa or is_ftexary) else 1,
                        format=(124 if is_ftexd else
                                97 if is_ftexh else
                                43 if (is_ftexs or is_ftexls) else
                                98 if is_ftexu32 else
                                107 if is_ftexrgba32 else
                                41 if is_ftexfetch else 37),
                        components=st('VkComponentMapping',
                                      r=0, g=0, b=0, a=0),
                        subresourceRange=st('VkImageSubresourceRange',
                            # ftex_dref: D16_UNORM is a depth aspect —
                            # DEPTH_BIT(2), not COLOR_BIT(1), or the view
                            # is invalid and the fetch reads 0.
                            aspectMask=2 if is_ftexd else 1,
                            baseMipLevel=0,
                            levelCount=(3 if (is_ftexlod or is_ftexi
                                              or is_ftexq or is_ftexpi
                                              or is_ftexbias)
                                        else 1),
                            baseArrayLayer=0,
                            layerCount=2 if (is_ftexa or is_ftexary)
                                            else 1)),
                    pView=X['tview'])),
                ('vkCreateSampler', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkSamplerCreateInfo',
                        flags=0,
                        magFilter=1 if (is_ftexl or is_ftexlod or is_ftexi
                                        or is_ftexpj or is_ftexpi
                                        or is_ftexary or is_ftexd
                                        or is_ftexbias)
                                      else 0,
                        minFilter=1 if (is_ftexl or is_ftexlod or is_ftexi
                                        or is_ftexpj or is_ftexpi
                                        or is_ftexary or is_ftexd
                                        or is_ftexbias)
                                      else 0,
                        # ftex_lod/ftexi/ftexpi/ftex_bias need
                        # mipmapMode=LINEAR so the lod picks m0,m1 with an
                        # fw trilinear blend.
                        mipmapMode=1 if (is_ftexlod or is_ftexi
                                         or is_ftexpi or is_ftexbias)
                                     else 0,
                        addressModeU=(3 if is_ftexc
                                      else 1 if is_ftexmir
                                      else 0 if (is_ftexr or is_ftexi
                                                 or is_ftexpj or is_ftexpi
                                                 or is_ftexdpi
                                                 or is_ftexdpe
                                                 or is_ftexbias)
                                      else 2),
                        addressModeV=(3 if is_ftexc
                                      else 1 if is_ftexmir
                                      else 0 if (is_ftexr or is_ftexi
                                                 or is_ftexpj or is_ftexpi
                                                 or is_ftexdpi
                                                 or is_ftexdpe
                                                 or is_ftexbias)
                                      else 2),
                        addressModeW=2,
                        mipLodBias=f32b(0.0), anisotropyEnable=0,
                        maxAnisotropy=0,
                        # ftex_dref: compareEnable + LESS_OR_EQUAL(3) so
                        # W_TX* runs the per-corner f_dcmp PCF path.
                        compareEnable=1 if is_ftexd else 0,
                        compareOp=3 if is_ftexd else 0,
                        # mip sessions: maxLod must admit the lod (le>0);
                        # maxLod=0 would clamp le->0 and collapse to mip0.
                        minLod=f32b(0.0),
                        maxLod=f32b(4.0 if (is_ftexlod or is_ftexi
                                           or is_ftexq or is_ftexpi
                                           or is_ftexbias)
                                    else 0.0),
                        borderColor=ftex_bc,
                        unnormalizedCoordinates=0),
                    pSampler=X['smp'])),
                ('vkCreateDescriptorPool', dict(
                    device=X['dev'],
                    pCreateInfo=st('VkDescriptorPoolCreateInfo',
                        maxSets=1, poolSizeCount=1,
                        pPoolSizes=[st('VkDescriptorPoolSize',
                                       type=1, descriptorCount=1)]),
                    pDescriptorPool=X['dp'])),
                ('vkAllocateDescriptorSets', dict(
                    device=X['dev'],
                    pAllocateInfo=st('VkDescriptorSetAllocateInfo',
                        descriptorPool=X['dp'], descriptorSetCount=1,
                        pSetLayouts=[X['dsl']]),
                    pDescriptorSets=[X['ds']])),
                ('vkUpdateDescriptorSets', dict(
                    device=X['dev'], descriptorWriteCount=1,
                    pDescriptorWrites=[st('VkWriteDescriptorSet',
                        dstSet=X['ds'], dstBinding=0, dstArrayElement=0,
                        descriptorCount=1, descriptorType=1,
                        pImageInfo=[st('VkDescriptorImageInfo',
                            sampler=X['smp'], imageView=X['tview'],
                            imageLayout=0)],
                        pTexelBufferView=[], pBufferInfo=[])],
                    descriptorCopyCount=0, pDescriptorCopies=[])),
            ]
        run_batches(compile_cmds(seg_a1))

        # vmem blob contents: vb words at 0, vb2 at 0x800 (wide); the
        # indirect buffer's slice at 0xC00 carries the draw operand at
        # +4 (word 0x301) and (drawindx) the u16 index list {0,1,2} at
        # +0x20 (word 0x308)
        vmem_words = vb_words + \
            ([0] * ((0x800 - 4 * len(vb_words)) // 4) +
             vb2_words if is_wide else [])
        if is_drawind or is_drawindx or is_dcnt:
            # drawindxmesh issues a repeated {0,1,2} index list so the
            # indexed draw spans multiple vertex batches and exercises
            # post-transform vertex reuse across batches.  The count is
            # the digits after 'drawindxmesh' (default 240, the most the
            # 0x200-byte ib2 index aperture holds).
            _icount = 3
            if is_dixmesh:
                _s = gfx.split('drawindxmesh', 1)[1]
                _n = ''
                for _c in _s:
                    if _c.isdigit():
                        _n += _c
                    else:
                        break
                _icount = int(_n) if _n else 240
            # drawindmd<N> packs N identical 16-byte commands back-to-back
            # (stride == command size); drawindx keeps the single 20-byte
            # struct plus its trailing index-list words below; dindcnt
            # packs _cdraw structs and a count u32 at buffer offset 0x100.
            vmem_words += [0] * (0x301 - len(vmem_words)) + \
                ([_icount, 1, 0, 0] * _mdraw if is_drawind
                 else [_icount, 1, 0, 0] * _cdraw if is_dcnt
                 else [_icount, 1, 0, 0, 0] * _imdraw if is_ixmd
                 else [_icount, 1, 0, 0, 0] * _cdraw if is_ixcnt
                 else [_icount, 1, 0, 0] + [0])
            if is_dcnt:
                # countBuffer==ib2, countBufferOffset=0x100 -> vmem word
                # 0x340 holds the u32 draw count the executor clamps
                vmem_words += [0] * (0x340 - len(vmem_words)) + [_ccount]
            if is_drawindx:
                if is_dixmesh:
                    _ix = [j % 3 for j in range(_icount)]
                    _iw = [(_ix[i + 1] << 16) | _ix[i]
                           for i in range(0, _icount, 2)]
                    vmem_words += [0] * (0x308 - len(vmem_words)) + _iw
                elif is_ixmd or is_ixcnt:
                    # relocated index list: ib2+0x100 -> vmem word 0x340,
                    # clear of the stride-stepped command block at 0x04
                    vmem_words += [0] * (0x340 - len(vmem_words)) + \
                        [0x0001_0000, 0x0000_0002]
                    if is_ixcnt:
                        # countBuffer==ib2, countBufferOffset=0x180 ->
                        # vmem word 0x360 holds the clamped u32 count
                        vmem_words += [0] * (0x360 - len(vmem_words)) + \
                            [_ccount]
                else:
                    # u16 {0,1,2} list = words 0x0001_0000/0x0000_0002;
                    # drawindxu8 packs the same indices as bytes
                    # {0,1,2,(pad)} = word 0x00020100 (indexTypeUint8).
                    vmem_words += [0] * (0x308 - len(vmem_words)) + \
                        ([0x0002_0100] if is_u8idx else
                         [0x0001_0000, 0x0000_0002])
        if is_interlock:
            vmem_words += [0] * (0x380 - len(vmem_words)) + history
        elif is_fsubo:
            vmem_words += [0] * (0x380 - len(vmem_words)) + \
                ([f32b(1.0), f32b(0.0), f32b(0.0), f32b(1.0)] +
                 [0] * 60   # minUniformBufferOffsetAlignment = 256
                 if is_fsubocopy else []) + \
                [f32b(0.0), f32b(1.0), f32b(0.0), f32b(1.0)]
        # blob+map the three memories; guest posts the vertex data at
        # the vb's mapped offset (vbwide: vb2 words at vmem+0x800)
        for rid, mem, init in (
                (RES_BLOB0, X['imem'], None),
                (RES_BLOB0 + 1, X['vmem'], vmem_words),
                (RES_BLOB0 + 2, X['rmem'], None)):
            base_b = create_blob_mem(
                rid, 0x10000 if mem == X['imem']
                else 0x1000 if mem == X['vmem'] else rb_bytes, mem)
            assert base_b is not None, 'memory blob refused'
            base_b = map_blob(rid)
            if init is not None:
                apw(base_b, init)
        if is_ds:
            # depth/depth-stencil image memory + readback buffer memory
            for rid, mem in ((RES_BLOB0 + 4, X['dmem']),
                             (RES_BLOB0 + 5, X['rb2mem'])):
                base_d = create_blob_mem(rid, 0x4000, mem)
                assert base_d is not None, 'depth memory blob refused'
                map_blob(rid)
        if is_mrt:
            # mrt attachment-1 image memory (0x10000 like imem) +
            # readback buffer memory (0x4000 like rmem/rb2mem)
            for rid, mem, sz in ((RES_BLOB0 + 6, X['imem2'], 0x10000),
                                 (RES_BLOB0 + 7, X['rb3mem'], 0x4000)):
                base_m = create_blob_mem(rid, sz, mem)
                assert base_m is not None, 'mrt memory blob refused'
                map_blob(rid)
        if is_mrt3:
            # mrt3 attachment-2 image memory + readback buffer memory at
            # RES_BLOB0 +10/+11 (clear of +8/+9 ms/dl, +16/+17/+24 spec).
            for rid, mem, sz in ((RES_BLOB0 + 10, X['imem3'], 0x10000),
                                 (RES_BLOB0 + 11, X['rb4mem'], 0x4000)):
                base_m3 = create_blob_mem(rid, sz, mem)
                assert base_m3 is not None, 'mrt3 memory blob refused'
                map_blob(rid)
        if is_mrt4:
            # mrt4 attachment-3 image memory + readback buffer memory at
            # RES_BLOB0 +12/+13.
            for rid, mem, sz in ((RES_BLOB0 + 12, X['imem4'], 0x10000),
                                 (RES_BLOB0 + 13, X['rb5mem'], 0x4000)):
                base_m4 = create_blob_mem(rid, sz, mem)
                assert base_m4 is not None, 'mrt4 memory blob refused'
                map_blob(rid)
        if is_mrt8:
            # mrt8 attachments 4..7 image+readback memory.  Free RES_BLOB0
            # slots (clear of +8/+9 ms/dl, +16 RES_EVICT, +17 RES_F,
            # +24 RES_FILL): att4 +14/+15, att5 +18/+19, att6 +20/+21,
            # att7 +22/+23.
            for rid, mem, sz in (
                    (RES_BLOB0 + 14, X['imem5'], 0x10000),
                    (RES_BLOB0 + 15, X['rb6mem'], 0x4000),
                    (RES_BLOB0 + 18, X['imem6'], 0x10000),
                    (RES_BLOB0 + 19, X['rb7mem'], 0x4000),
                    (RES_BLOB0 + 20, X['imem7'], 0x10000),
                    (RES_BLOB0 + 21, X['rb8mem'], 0x4000),
                    (RES_BLOB0 + 22, X['imem8'], 0x10000),
                    (RES_BLOB0 + 23, X['rb9mem'], 0x4000)):
                base_m8 = create_blob_mem(rid, sz, mem)
                assert base_m8 is not None, 'mrt8 memory blob refused'
                map_blob(rid)
        if is_xcpy:
            # msaa i2i copy destination image memory — zero-init like
            # rimem (an incomplete per-sample copy leaves stale planes
            # the resolve then exposes).  RES_BLOB0+25 is clear of the
            # +0..+15/+18..+23 image slots and the +16/+17/+24 spec ids.
            base_x = create_blob_mem(RES_BLOB0 + 25, 0x10000, X['ximem'])
            assert base_x is not None, 'ximg memory blob refused'
            map_blob(RES_BLOB0 + 25)
        if is_tex:
            # 1x1 RGBA8 texel at tmem+0 — the sampled colour (tri_w)
            base_t = create_blob_mem(RES_BLOB0 + 3, 0x1000, X['tmem'])
            assert base_t is not None, 'texture memory blob refused'
            base_t = map_blob(RES_BLOB0 + 3)
            # 1x1 RGBA8 texel(s): layer 0 always, plus layer 1 for the
            # arrayed-image variant (uniform colour keeps tri_w)
            if (is_ftexlod or is_ftexi or is_ftexq or is_ftexpi
                    or is_ftexbias):
                # 3-mip RGBA8 chain: every level pitch=16 words
                # (align(dim*4,64)=64B); mip m occupies dim_m*16 words at
                # the cumulative img_walk offset (mip0 64w, mip1 32w,
                # mip2 16w).  mip0 content is never sampled at lod=1.5 but
                # reserves its footprint so mip1/mip2 land correctly.
                _timg = []
                for _m in range(3):
                    _dm = MIP_DIM[_m]
                    for _y in range(_dm):
                        _row = [0] * 16
                        for _x in range(_dm):
                            _row[_x] = _mtel(_m, _x, _y)
                        _timg += _row
                apw(base_t, _timg)
            elif is_ftexary:
                # 2-layer 4x4 RGBA8 array: pitch=align(4*4,64)=16 words,
                # 4 rows -> 64 words/layer; layer L texel(x,y) at word
                # L*64 + y*16 + x.  DISTINCT _atel content per layer.
                _timg = []
                for _l in range(2):
                    for _y in range(TEX_H):
                        _row = [0] * 16
                        for _x in range(TEX_W):
                            _row[_x] = _atel(_l, _x, _y)
                        _timg += _row
                apw(base_t, _timg)
            elif is_ftexd:
                # 4x4 D16_UNORM depth map: bpp=2 -> pitch=align(4*2,64)
                # =64B=16 words; texel(x,y) u16 at byte y*64+x*2 -> word
                # y*16+x//2, u16 lane (x%2).  word0=texel0|texel1<<16,
                # word1=texel2|texel3<<16, rest of the 16w row zero.
                _timg = []
                for _y in range(TEX_H):
                    _row = [0] * 16
                    for _x in range(TEX_W):
                        _row[_x // 2] |= _dtel(_x, _y) << (16 * (_x & 1))
                    _timg += _row
                apw(base_t, _timg)
            elif is_ftexfetch:
                # 4x4 R8G8B8A8_UINT: bpp=4 -> pitch=align(4*4,64)=64B=
                # 16 words/row, texel(x,y) at word y*16+x — identical
                # layout to RGBA8_UNORM, only the decode differs (raw
                # uint8, no *0x101).  _utel gives 4 distinct uint8/texel.
                _timg = []
                for _y in range(TEX_H):
                    _row = [0] * 16
                    for _x in range(TEX_W):
                        _row[_x] = _utel(_x, _y)
                    _timg += _row
                apw(base_t, _timg)
            elif is_ftexu32:
                # 4x4 R32_UINT: bpp=4 -> pitch=align(4*4,64)=64B=16
                # words/row, texel(x,y) u32 at word y*16+x — identical
                # layout to R8G8B8A8_UINT (both 4B/texel), only the
                # decode differs (fmt10 packs the whole u32 into fc[0]).
                _timg = []
                for _y in range(TEX_H):
                    _row = [0] * 16
                    for _x in range(TEX_W):
                        _row[_x] = _u32tel(_x, _y)
                    _timg += _row
                apw(base_t, _timg)
            elif is_ftexrgba32:
                # 4x4 R32G32B32A32_UINT: bpp=16 -> pitch=align(4*16,64)
                # =64B=16 words/row; texel(x,y) = 4 u32 channel words at
                # _row[4*x + c] (R,G,B,A).  _rgba32tel gives 4 distinct
                # u32 channels/texel.
                _timg = []
                for _y in range(TEX_H):
                    _row = [0] * 16
                    for _x in range(TEX_W):
                        _r, _g, _b, _a = _rgba32tel(_x, _y)
                        _row[4 * _x] = _r
                        _row[4 * _x + 1] = _g
                        _row[4 * _x + 2] = _b
                        _row[4 * _x + 3] = _a
                    _timg += _row
                apw(base_t, _timg)
            elif is_ftexm:
                # W_TXM pitch = align(w*bpp,64); RGBA8 = 4bpp -> 64B = 16
                # words/row, texel(x,y) at word y*16+x; RGBA16F = 8bpp ->
                # texel is 2 words at y*16+2x (rest of row zero-padded).
                _bpp = 8 if is_ftexh else 4
                _pit_w = ((TEX_W * _bpp + 63) & ~63) // 4
                _timg = []
                for _y in range(TEX_H):
                    _row = [0] * _pit_w
                    for _x in range(TEX_W):
                        if is_ftexh:
                            _w0, _w1 = TEX16[_y * TEX_W + _x]
                            _row[2 * _x] = _w0
                            _row[2 * _x + 1] = _w1
                        else:
                            _row[_x] = TEX_TEXELS[_y * TEX_W + _x]
                    _timg += _row
                apw(base_t, _timg)
            else:
                apw(base_t, [tri_w] * (2 if is_ftexa else 1))

        # draw-state records — recorded into cbdraw (the SECONDARY cb2
        # for is_secnd, else the primary cb).  BeginRenderPass/EndRender
        # Pass, the readback barriers/copies and Begin/EndCommandBuffer
        # always stay on the primary cb; only the pipeline/vertex/
        # viewport/scissor/draw state moves into the secondary.
        cbdraw = X['cb2'] if is_secnd else X['cb']
        draw_recs = [
            ('vkCmdBindPipeline', dict(
                commandBuffer=cbdraw, pipelineBindPoint=0,
                pipeline=X['gp'])),
        ] + ([
            # gpush: stage the push_constant block the fs_push FS reads —
            # vec4 pc = (0.1,0.2,0.3,1.0); stageFlags 0x11 covers
            # VERTEX|FRAGMENT so the value is visible to the FS stage.
            # bindings._push validates offset/size/stage coverage and
            # stages per-(stage,word) into operation.push.
            ('vkCmdPushConstants2' if is_pc2 else 'vkCmdPushConstants',
             dict(commandBuffer=cbdraw, layout=X['pl'],
                  stageFlags=0x11, offset=0, size=16,
                  pValues=b''.join(struct.pack('<f', w)
                                   for w in (0.1, 0.2, 0.3, 1.0)))
             if not is_pc2 else
             dict(commandBuffer=cbdraw,
                  pPushConstantsInfo=st('VkPushConstantsInfo',
                      layout=X['pl'], stageFlags=0x11, offset=0, size=16,
                      pValues=b''.join(struct.pack('<f', w)
                                       for w in (0.1, 0.2, 0.3, 1.0))))),
        ] if is_gpush else []) + ([
            # fsubopush/ftexpush: push the single descriptor write through
            # vkCmdPushDescriptorSet instead of binding a descriptor set.
            # dstSet is a LOOKUP handle the push decoder ignores; the
            # pushed (set=0,binding=0,element=0) write is the sole
            # descriptor source resolve() sees (no vkCmdBindDescriptorSets
            # -> self.sets stays empty -> the push overlay must supply it).
            # fsubopush pushes the UBO (buffer dtype); ftexpush pushes the
            # COMBINED_IMAGE_SAMPLER (image dtype 1) — the same
            # VkDescriptorImageInfo {sampler,imageView,imageLayout} the
            # bound vkUpdateDescriptorSets writes, so the resolved record
            # is byte-identical and only the push-vs-bind path differs.
            ('vkCmdPushDescriptorSet', dict(
                commandBuffer=cbdraw, pipelineBindPoint=0, layout=X['pl'],
                set=0, descriptorWriteCount=1,
                pDescriptorWrites=[st('VkWriteDescriptorSet',
                    dstSet=X['ds'], dstBinding=0, dstArrayElement=0,
                    descriptorCount=1,
                    descriptorType=1 if is_ftexpush else fs_buffer_type,
                    pImageInfo=([st('VkDescriptorImageInfo',
                                    sampler=X['smp'], imageView=X['tview'],
                                    imageLayout=0)]
                                if is_ftexpush else []),
                    pTexelBufferView=[],
                    pBufferInfo=([st('VkDescriptorBufferInfo',
                                    buffer=X['ubo'], offset=0,
                                    range=fs_buffer_bytes)]
                                 if not is_ftexpush else []))]))
            if (is_fsubopush or is_ftexpush) else
            ('vkCmdBindDescriptorSets', dict(
                commandBuffer=cbdraw, pipelineBindPoint=0,
                layout=X['pl'], firstSet=0, descriptorSetCount=1,
                pDescriptorSets=[X['ds']], dynamicOffsetCount=0,
                pDynamicOffsets=[])),
        ] if (has_fs_buffer or is_tex) else []) + [
            (('vkCmdBindVertexBuffers2' if is_vb2 and not is_wide
              else 'vkCmdBindVertexBuffers'), dict(
                commandBuffer=cbdraw, firstBinding=0,
                bindingCount=5 if is_wide else 1,
                pBuffers=([X['vb'], X['vb'], X['vb'], X['vb'], X['vb2']]
                          if is_wide else [X['vb']]),
                pOffsets=[0] * 5 if is_wide else [0],
                **({'pSizes': [72], 'pStrides': [24]}
                   if is_vb2 and not is_wide else {}))),
        ] + ([] if is_statvp else [
            # statvp emits no SetViewport/SetScissor — coverage must
            # come from the pipeline-baked state.  withcnt swaps both
            # for the count=1 *WithCount forms (same VP/SC values).
            (('vkCmdSetViewportWithCount', dict(
                commandBuffer=cbdraw, viewportCount=1,
                pViewports=[st('VkViewport', x=f32b(0.0), y=f32b(0.0),
                               width=f32b(64.0), height=f32b(64.0),
                               minDepth=f32b(0.0), maxDepth=f32b(1.0))]))
             if is_wc else
             ('vkCmdSetViewport', dict(
                commandBuffer=cbdraw, firstViewport=0, viewportCount=1,
                pViewports=[st('VkViewport', x=f32b(0.0), y=f32b(0.0),
                               width=f32b(64.0), height=f32b(64.0),
                               minDepth=f32b(0.0), maxDepth=f32b(1.0))]))),
            (('vkCmdSetScissorWithCount', dict(
                commandBuffer=cbdraw, scissorCount=1,
                pScissors=[st('VkRect2D',
                    offset=st('VkOffset2D', x=SC[0], y=SC[1]),
                    extent=st('VkExtent2D',
                              width=SC[2], height=SC[3]))]))
             if is_wc else
             ('vkCmdSetScissor', dict(
                commandBuffer=cbdraw, firstScissor=0, scissorCount=1,
                pScissors=[st('VkRect2D',
                    offset=st('VkOffset2D', x=SC[0], y=SC[1]),
                    extent=st('VkExtent2D',
                              width=SC[2], height=SC[3]))]))),
        ]) + ([] if not is_wline else [
            # wline: VK_DYNAMIC_STATE_LINE_WIDTH was declared above, so the
            # dynamic lineWidth overrides the bounded create-info 1.0 —
            # vkCmdSetLineWidth carries one fp32 (5.0 -> f_line_w 5px band).
            ('vkCmdSetLineWidth', dict(
                commandBuffer=cbdraw, lineWidth=f32b(5.0))),
        ]) + ([] if not is_drawindx else [
            # drawindx binds the u16 {0,1,2} list inside ib2 before
            # the indexed indirect record; drawindxib2 rides the *2
            # operand (offset + byte-size bound) instead
            ('vkCmdBindIndexBuffer2' if is_ib2 else 'vkCmdBindIndexBuffer',
             dict(commandBuffer=cbdraw, buffer=X['ib2'],
                  offset=(0x100 if (is_ixmd or is_ixcnt) else 0x20),
                  indexType=(1000265000 if is_u8idx else 0),
                  **({'size': 0x100} if is_ib2 else {}))),
        ]) + [
            ([('vkCmdDrawIndirect', dict(
                commandBuffer=cbdraw, buffer=X['ib2'], offset=4,
                drawCount=_mdraw, stride=16))] if is_drawind else
             [('vkCmdDrawIndirectCount', dict(
                 commandBuffer=cbdraw, buffer=X['ib2'], offset=4,
                 countBuffer=X['ib2'], countBufferOffset=0x100,
                 maxDrawCount=_cmax, stride=16))] if is_dcnt else
             [('vkCmdDrawIndexedIndirectCount', dict(
                 commandBuffer=cbdraw, buffer=X['ib2'], offset=4,
                 countBuffer=X['ib2'], countBufferOffset=0x180,
                 maxDrawCount=_cmax, stride=20))] if is_ixcnt else
             [('vkCmdDrawIndexedIndirect', dict(
                 commandBuffer=cbdraw, buffer=X['ib2'], offset=4,
                 drawCount=_imdraw, stride=20))] if is_ixmd else
             [('vkCmdDrawIndexedIndirect', dict(
                 commandBuffer=cbdraw, buffer=X['ib2'], offset=4,
                 drawCount=1, stride=20))] if is_drawindx else
             [('vkCmdDraw', dict(
                 commandBuffer=cbdraw,
                 vertexCount=51 if is_interlock else 6 if is_dpair else
                 PTS_N if is_pts else 2 if is_line else 3,
                 instanceCount=INST_N if is_inst else 1,
                 firstVertex=0, firstInstance=0))])[0],
        ]
        pre_recs = [
            ('vkBeginCommandBuffer', dict(
                commandBuffer=X['cb'],
                pBeginInfo=st('VkCommandBufferBeginInfo', flags=0,
                              pInheritanceInfo=None))),
            ('vkCmdBeginRenderPass', dict(
                commandBuffer=X['cb'],
                pRenderPassBegin=st('VkRenderPassBeginInfo',
                    renderPass=X['rp'], framebuffer=X['fb'],
                    renderArea=st('VkRect2D',
                        offset=st('VkOffset2D', x=0, y=0),
                        extent=st('VkExtent2D', width=CW, height=CH)),
                    clearValueCount=(n_col
                                     + (1 if is_ds else 0)),
                    pClearValues=[st('VkClearValue',
                        color=st('VkClearColorValue',
                                 uint32=[f32b(c) for c in
                                         ((0.2, 0.4, 0.6, 1.0)
                                          if is_lop else
                                          (0.25, 0.5, 0.125, 0.375)
                                          if is_bop or is_bfac else
                                          (0.2, 0.2, 0.2, 1.0)
                                          if is_blend else
                                          (0.0, 0.0, 0.0, 1.0))]))] + ([
                        # mrt attachment-1 clear: DISTINCT (0,0,1,1) so the
                        # per-attachment clearv_q[att*4] indexing is
                        # observable — identical clears would leave the
                        # att*4 clear path dark.  -> UNORM8 (0,0,255,255)
                        # = 0xFFFF0000 for uncovered att1 px.
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(c) for c in
                                            (0.0, 0.0, 1.0, 1.0)]))]
                        if is_mrt else []) + ([
                        # mrt3 attachment-2 clear: DISTINCT (0,1,0,1) ->
                        # UNORM8 (0,255,0,255) = 0xFF00FF00 — a third
                        # distinct clearv_q[att*4] value so att2's
                        # per-attachment clear indexing is observable.
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(c) for c in
                                            (0.0, 1.0, 0.0, 1.0)]))]
                        if is_mrt3 else []) + ([
                        # mrt4 attachment-3 clear: DISTINCT (1,1,0,1) ->
                        # UNORM8 (255,255,0,255) = 0xFF00FFFF — fourth
                        # distinct clearv_q[att*4] value.
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(c) for c in
                                            (1.0, 1.0, 0.0, 1.0)]))]
                        if is_mrt4 else []) + ([
                        # mrt8 attachments 4..7 clears: four further
                        # DISTINCT (r,g,b,1) tuples -> distinct
                        # clearv_q[att*4] UNORM8 words so each of att4-7's
                        # per-attachment clear indexing stays observable:
                        #   att4 (1,0,0,1)->0xFF0000FF  att5 (0,1,1,1)->0xFFFFFF00
                        #   att6 (1,0,1,1)->0xFFFF00FF  att7 (1,1,1,1)->0xFFFFFFFF
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(c) for c in
                                            (1.0, 0.0, 0.0, 1.0)])),
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(c) for c in
                                            (0.0, 1.0, 1.0, 1.0)])),
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(c) for c in
                                            (1.0, 0.0, 1.0, 1.0)])),
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(c) for c in
                                            (1.0, 1.0, 1.0, 1.0)]))]
                        if is_mrt8 else []) + ([
                        # the wire union has no depthStencil arm — cmdexec
                        # reads clearv_q[att*4] as the depth value, so the
                        # bits ride the colour uint32[0] slot (0.5f write,
                        # 1.0f LESS far-plane / 0.0f GREATER near-plane).
                        # For D24S8 the raster CLEAR packs {stencil,depth}
                        # — stencil byte = clear_color[1][7:0] (uint32[1]
                        # slot; 0 for the op sessions, 0x33 for is_stclr).
                        st('VkClearValue',
                           color=st('VkClearColorValue',
                                    uint32=[f32b(dp_clear if is_dpair
                                                 else 0.5),
                                            0x33 if is_stclr else 0,
                                            0, 0]))]
                        if is_ds else [])),
                contents=0)),
        ]
        # render-pass tail: EndRenderPass + readback barriers/copies +
        # EndCommandBuffer — always recorded on the primary cb.
        # msaa: the primary colour attachment resolves into the 1x
        # rimg, and the readback copies rimg; otherwise it copies img.
        rbimg = X['rimg'] if is_msaa else X['img']
        # msaa xfer clear: vkCmdClearColorImage rewrites every sample
        # plane of the MSAA attachment (xfer CLEARI per-sample sweep)
        # before the resolve averages them into rimg.
        xclr_rec = []
        if is_xclr:
            xclr_rec = [('vkCmdClearColorImage', dict(
                commandBuffer=X['cb'], image=X['img'], imageLayout=5,
                pColor=st('VkClearColorValue',
                          uint32=[F32_H, F32_Q, F32_TQ, F32_ONE]),
                rangeCount=1,
                pRanges=[st('VkImageSubresourceRange', aspectMask=1,
                            baseMipLevel=0, levelCount=1,
                            baseArrayLayer=0, layerCount=1)]))]
        # msaa i2i copy: vkCmdCopyImage replicates every sample plane of
        # the attachment into ximg (the xfer I2I per-sample sweep); the
        # resolve below then averages ximg instead of img.  A 1:1
        # full-image copy is the per-plane identity, so the oracle's
        # resolved exp is unchanged.
        xcpy_rec = []
        xcpy_src = X['img']
        if is_xcpy:
            xcpy_rec = [('vkCmdCopyImage', dict(
                commandBuffer=X['cb'],
                srcImage=X['img'], srcImageLayout=5,
                dstImage=X['ximg'], dstImageLayout=5,
                regionCount=1, pRegions=[st('VkImageCopy',
                    srcSubresource=st('VkImageSubresourceLayers',
                        aspectMask=1, mipLevel=0, baseArrayLayer=0,
                        layerCount=1),
                    srcOffset=st('VkOffset3D', x=0, y=0, z=0),
                    dstSubresource=st('VkImageSubresourceLayers',
                        aspectMask=1, mipLevel=0, baseArrayLayer=0,
                        layerCount=1),
                    dstOffset=st('VkOffset3D', x=0, y=0, z=0),
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1))]))]
            xcpy_src = X['ximg']
        post_recs = [
            ('vkCmdEndRenderPass', dict(commandBuffer=X['cb'])),
        ] + xclr_rec + xcpy_rec + ([
            # msaa resolve: average the MSAA sample planes of the
            # resolve source (img, or ximg after the i2i copy) into
            # the 1x rimg (same extent/format).  The readback below
            # then copies rimg, yielding the resolved image the oracle
            # models.
            ('vkCmdResolveImage', dict(
                commandBuffer=X['cb'],
                srcImage=xcpy_src, srcImageLayout=5,
                dstImage=X['rimg'], dstImageLayout=5,
                regionCount=1, pRegions=[st('VkImageResolve',
                    srcSubresource=st('VkImageSubresourceLayers',
                        aspectMask=1, mipLevel=0, baseArrayLayer=0,
                        layerCount=1),
                    srcOffset=st('VkOffset3D', x=0, y=0, z=0),
                    dstSubresource=st('VkImageSubresourceLayers',
                        aspectMask=1, mipLevel=0, baseArrayLayer=0,
                        layerCount=1),
                    dstOffset=st('VkOffset3D', x=0, y=0, z=0),
                    extent=st('VkExtent3D', width=CW, height=CH,
                              depth=1))])),
        ] if is_msaa else []) + ([
            ('vkCmdPipelineBarrier', dict(
                commandBuffer=X['cb'],
                srcStageMask=0x400, dstStageMask=0x1000,
                dependencyFlags=0,
                memoryBarrierCount=0, pMemoryBarriers=[],
                bufferMemoryBarrierCount=0, pBufferMemoryBarriers=[],
                imageMemoryBarrierCount=1,
                pImageMemoryBarriers=[st('VkImageMemoryBarrier',
                    srcAccessMask=0x400, dstAccessMask=0x1000,
                    oldLayout=5, newLayout=5,
                    srcQueueFamilyIndex=0xFFFFFFFF,
                    dstQueueFamilyIndex=0xFFFFFFFF,
                    image=rbimg,
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1))])),
            ('vkCmdCopyImageToBuffer', dict(
                commandBuffer=X['cb'],
                srcImage=rbimg, srcImageLayout=5,
                dstBuffer=X['rb'], regionCount=1,
                pRegions=[st('VkBufferImageCopy',
                    bufferOffset=0, bufferRowLength=0,
                    bufferImageHeight=0,
                    imageSubresource=st('VkImageSubresourceLayers',
                                        aspectMask=1, mipLevel=0,
                                        baseArrayLayer=0, layerCount=1),
                    imageOffset=st('VkOffset3D', x=0, y=0, z=0),
                    imageExtent=st('VkExtent3D', width=CW, height=CH,
                                   depth=1))])),
        ]) + ([
            # mrt attachment-1 readback: img2 (colour aspectMask=1) -> rb3,
            # same barrier+copy shape as the primary colour image.
            ('vkCmdPipelineBarrier', dict(
                commandBuffer=X['cb'],
                srcStageMask=0x400, dstStageMask=0x1000,
                dependencyFlags=0,
                memoryBarrierCount=0, pMemoryBarriers=[],
                bufferMemoryBarrierCount=0, pBufferMemoryBarriers=[],
                imageMemoryBarrierCount=1,
                pImageMemoryBarriers=[st('VkImageMemoryBarrier',
                    srcAccessMask=0x400, dstAccessMask=0x1000,
                    oldLayout=5, newLayout=5,
                    srcQueueFamilyIndex=0xFFFFFFFF,
                    dstQueueFamilyIndex=0xFFFFFFFF,
                    image=X['img2'],
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1))])),
            ('vkCmdCopyImageToBuffer', dict(
                commandBuffer=X['cb'],
                srcImage=X['img2'], srcImageLayout=5,
                dstBuffer=X['rb3'], regionCount=1,
                pRegions=[st('VkBufferImageCopy',
                    bufferOffset=0, bufferRowLength=0,
                    bufferImageHeight=0,
                    imageSubresource=st('VkImageSubresourceLayers',
                                        aspectMask=1, mipLevel=0,
                                        baseArrayLayer=0, layerCount=1),
                    imageOffset=st('VkOffset3D', x=0, y=0, z=0),
                    imageExtent=st('VkExtent3D', width=CW, height=CH,
                                   depth=1))])),
        ] if is_mrt else []) + ([
            # mrt3 attachment-2 readback: img3 (colour aspectMask=1) -> rb4,
            # same barrier+copy shape as img2->rb3.
            ('vkCmdPipelineBarrier', dict(
                commandBuffer=X['cb'],
                srcStageMask=0x400, dstStageMask=0x1000,
                dependencyFlags=0,
                memoryBarrierCount=0, pMemoryBarriers=[],
                bufferMemoryBarrierCount=0, pBufferMemoryBarriers=[],
                imageMemoryBarrierCount=1,
                pImageMemoryBarriers=[st('VkImageMemoryBarrier',
                    srcAccessMask=0x400, dstAccessMask=0x1000,
                    oldLayout=5, newLayout=5,
                    srcQueueFamilyIndex=0xFFFFFFFF,
                    dstQueueFamilyIndex=0xFFFFFFFF,
                    image=X['img3'],
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1))])),
            ('vkCmdCopyImageToBuffer', dict(
                commandBuffer=X['cb'],
                srcImage=X['img3'], srcImageLayout=5,
                dstBuffer=X['rb4'], regionCount=1,
                pRegions=[st('VkBufferImageCopy',
                    bufferOffset=0, bufferRowLength=0,
                    bufferImageHeight=0,
                    imageSubresource=st('VkImageSubresourceLayers',
                                        aspectMask=1, mipLevel=0,
                                        baseArrayLayer=0, layerCount=1),
                    imageOffset=st('VkOffset3D', x=0, y=0, z=0),
                    imageExtent=st('VkExtent3D', width=CW, height=CH,
                                   depth=1))])),
        ] if is_mrt3 else []) + ([
            # mrt4 attachment-3 readback: img4 (colour aspectMask=1) -> rb5,
            # same barrier+copy shape as img3->rb4.
            ('vkCmdPipelineBarrier', dict(
                commandBuffer=X['cb'],
                srcStageMask=0x400, dstStageMask=0x1000,
                dependencyFlags=0,
                memoryBarrierCount=0, pMemoryBarriers=[],
                bufferMemoryBarrierCount=0, pBufferMemoryBarriers=[],
                imageMemoryBarrierCount=1,
                pImageMemoryBarriers=[st('VkImageMemoryBarrier',
                    srcAccessMask=0x400, dstAccessMask=0x1000,
                    oldLayout=5, newLayout=5,
                    srcQueueFamilyIndex=0xFFFFFFFF,
                    dstQueueFamilyIndex=0xFFFFFFFF,
                    image=X['img4'],
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=1, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1))])),
            ('vkCmdCopyImageToBuffer', dict(
                commandBuffer=X['cb'],
                srcImage=X['img4'], srcImageLayout=5,
                dstBuffer=X['rb5'], regionCount=1,
                pRegions=[st('VkBufferImageCopy',
                    bufferOffset=0, bufferRowLength=0,
                    bufferImageHeight=0,
                    imageSubresource=st('VkImageSubresourceLayers',
                                        aspectMask=1, mipLevel=0,
                                        baseArrayLayer=0, layerCount=1),
                    imageOffset=st('VkOffset3D', x=0, y=0, z=0),
                    imageExtent=st('VkExtent3D', width=CW, height=CH,
                                   depth=1))])),
        ] if is_mrt4 else []) + (
            _att8_rb('img5', 'rb6') + _att8_rb('img6', 'rb7') +
            _att8_rb('img7', 'rb8') + _att8_rb('img8', 'rb9')
            if is_mrt8 else []) + ([
            ('vkCmdPipelineBarrier', dict(
                commandBuffer=X['cb'],
                srcStageMask=0x400, dstStageMask=0x1000,
                dependencyFlags=0,
                memoryBarrierCount=0, pMemoryBarriers=[],
                bufferMemoryBarrierCount=0, pBufferMemoryBarriers=[],
                imageMemoryBarrierCount=1,
                pImageMemoryBarriers=[st('VkImageMemoryBarrier',
                    srcAccessMask=0x400, dstAccessMask=0x1000,
                    oldLayout=5, newLayout=5,
                    srcQueueFamilyIndex=0xFFFFFFFF,
                    dstQueueFamilyIndex=0xFFFFFFFF,
                    image=X['dimg'],
                    subresourceRange=st('VkImageSubresourceRange',
                                        aspectMask=2, baseMipLevel=0,
                                        levelCount=1, baseArrayLayer=0,
                                        layerCount=1))])),
            ('vkCmdCopyImageToBuffer', dict(
                commandBuffer=X['cb'],
                srcImage=X['dimg'], srcImageLayout=5,
                dstBuffer=X['rb2'], regionCount=1,
                pRegions=[st('VkBufferImageCopy',
                    bufferOffset=0, bufferRowLength=0,
                    bufferImageHeight=0,
                    imageSubresource=st('VkImageSubresourceLayers',
                                        aspectMask=2, mipLevel=0,
                                        baseArrayLayer=0, layerCount=1),
                    imageOffset=st('VkOffset3D', x=0, y=0, z=0),
                    imageExtent=st('VkExtent3D', width=CW, height=CH,
                                   depth=1))])),
        ] if is_ds else []) + [
            ('vkEndCommandBuffer', dict(commandBuffer=X['cb'])),
        ]
        if is_secnd:
            # Graphics secondary CB: cb2 is recorded FIRST (level=
            # SECONDARY, inheritanceInfo binds renderPass+subpass+
            # framebuffer) holding every draw-state record; the primary
            # then runs BeginRenderPass -> ExecuteCommands([cb2]) ->
            # EndRenderPass.  Exercises cmdexec's one-deep secondary
            # stack on CLS_WORK draw records with the primary's active
            # render-pass attachments.
            seg_a2 = ([
                ('vkBeginCommandBuffer', dict(
                    commandBuffer=X['cb2'],
                    pBeginInfo=st('VkCommandBufferBeginInfo', flags=0,
                        pInheritanceInfo=st(
                            'VkCommandBufferInheritanceInfo',
                            renderPass=X['rp'], subpass=0,
                            framebuffer=X['fb'], occlusionQueryEnable=0,
                            queryFlags=0, pipelineStatistics=0)))),
            ] + draw_recs + [
                ('vkEndCommandBuffer', dict(commandBuffer=X['cb2'])),
            ] + pre_recs + [
                ('vkCmdExecuteCommands', dict(
                    commandBuffer=X['cb'], commandBufferCount=1,
                    pCommandBuffers=[X['cb2']])),
            ] + post_recs)
        else:
            # msub: NextSubpass sits between BeginRenderPass (end of
            # pre_recs) and the draw-state records — advances the active
            # subpass 0->1 so the pipeline(subpass=1) draw is admitted.
            seg_a2 = (pre_recs +
                      ([('vkCmdNextSubpass', dict(
                          commandBuffer=X['cb'], contents=0))]
                       if is_ms else []) +
                      draw_recs + post_recs)
        note("B'' segment A2: record BeginRP/draw/EndRP/barrier/I2B")
        run_batches(compile_cmds(seg_a2))

        seg_b = [
            ('vkQueueSubmit', dict(
                queue=X['queue'], submitCount=1,
                pSubmits=[st(
                    'VkSubmitInfo', waitSemaphoreCount=0,
                    pWaitSemaphores=[], pWaitDstStageMask=[],
                    commandBufferCount=1,
                    pCommandBuffers=[X['cb']],
                    signalSemaphoreCount=0,
                    pSignalSemaphores=[])],
                fence=X['fen'])),
            ('vkDeviceWaitIdle', dict(device=X['dev'])),
            ('vkWaitForFences', dict(
                device=X['dev'], fenceCount=1, pFences=[X['fen']],
                waitAll=1, timeout=0xFFFFFFFFFFFFFFFF)),
            ('vkGetFenceStatus', dict(device=X['dev'],
                                      fence=X['fen'])),
        ]
        note("B'' segment B: QueueSubmit + wait")
        if recovery:
            # A returned work fault increments CmdExec's context fault
            # record, not the device-loss bit. Check that record in RTL.
            run_batches(compile_cmds(seg_b))
            fault_ssbo = (tm.blobs[RES_BLOB0 + 1]['base_w'] << 2) + 0xe00
            if late_write:
                # Both stores of token 1 reached memory. Only the second
                # acknowledgement was delayed; retry cannot undo the store.
                history = history.copy()
                history[1] = history[0]
                history[0] = (history[0] * 33 + 1) & 0xffffffff
            W(TP_CHECK, CK_APR, len(history), fault_ssbo)
            for j, word in enumerate(history):
                rec(EK_APRCHK, fault_ssbo + 4 * j, word, word, 0)
            note('internal watchdog: %s, reset fence and resubmit' %
                 ('token 1 committed' if late_write else 'untouched SSBO'))
            run_batches(compile_cmds([
                ('vkResetFences', dict(device=X['dev'], fenceCount=1,
                                       pFences=[X['fen']]))] + seg_b))
        else:
            run_batches(compile_cmds(seg_b))

        # ---- readback gate: all words of the packed image ---- #
        if is_interlock:
            ssbo = (tm.blobs[RES_BLOB0 + 1]['base_w'] << 2) + 0xe00
            expected_history = history.copy()

            def check_ordered_draw():
                for token in range(1, 18):
                    expected_history[token] = expected_history[0]
                    expected_history[0] = (expected_history[0] * 33 + token) & 0xffffffff
                W(TP_CHECK, CK_APR, len(expected_history), ssbo)
                for j, word in enumerate(expected_history):
                    rec(EK_APRCHK, ssbo + 4 * j, word, word, 0)
                note('ordered SSBO: accumulator, 17 predecessors, two guards')

            check_ordered_draw()
            if refill:
                # Distinct module handles displace both unpinned stages.
                # Keep the pipeline, command buffer and mapped SSBO intact.
                churn = [0x7000_0000_2000 + i * 0x1000_0001 for i in range(SH_SLOTS)]
                run_batches(compile_cmds([
                    ('vkCreateShaderModule', dict(
                        device=X['dev'], pShaderModule=h,
                        pCreateInfo=st('VkShaderModuleCreateInfo',
                                       codeSize=len(vs_spv) * 4, pCode=vs_spv)))
                    for h in churn]))
                note('reset fence and resubmit after shader residency eviction')
                run_batches(compile_cmds([
                    ('vkResetFences', dict(device=X['dev'], fenceCount=1,
                                           pFences=[X['fen']]))] + seg_b))
                check_ordered_draw()
                run_batches(compile_cmds([
                    ('vkDestroyShaderModule', dict(device=X['dev'], shaderModule=h))
                    for h in churn]))
        rst_, _rs, rbe = fm.resolve(X['rb'], KIND['VkBuffer'])
        rb_off = tm.blobs[RES_BLOB0 + 2]['base_w'] << 2
        if is_r8un or is_rg8un:
            # sub-word colour readback: the copy buffer holds packed
            # pixels in row-major order — R8_UNORM keeps 4 px/word
            # (the stored byte is the canonical word's R byte),
            # R8G8_UNORM keeps 2 px/word (the stored u16 is the
            # canonical R|G<<8 half).  exp_img stays the canonical
            # 32-bit RGBA8 word per pixel; only the gate packing
            # differs.
            if is_r8un:
                _npw, _sh, _pm = 4, 8, 0xFF
            else:
                _npw, _sh, _pm = 2, 16, 0xFFFF
            W(TP_CHECK, CK_APR, CW * CH // _npw, rb_off)
            for k in range(CW * CH // _npw):
                _w = 0
                for i in range(_npw):
                    _w |= (exp_img[_npw * k + i] & _pm) << (_sh * i)
                rec(EK_APRCHK, rb_off + 4 * k, _w, _w, 0)
            note('sub-word readback gate: %d words'
                 % (CW * CH // _npw,))
        elif is_rgba16f:
            # RGBA16F readback: each 8 B pixel is two little-endian
            # 32-bit words — low {G16,R16} (bytes R,G), high {A16,B16}
            # (bytes B,A).  exp_img[j] is the packed 64-bit {A,B,G,R}.
            W(TP_CHECK, CK_APR, CW * CH * 2, rb_off)
            for j in range(CW * CH):
                _p = exp_img[j]
                rec(EK_APRCHK, rb_off + 8 * j, _p & 0xFFFFFFFF,
                    _p & 0xFFFFFFFF, 0)
                rec(EK_APRCHK, rb_off + 8 * j + 4, _p >> 32,
                    _p >> 32, 0)
            note('rgba16f readback gate: %d words'
                 % (CW * CH * 2,))
        else:
            if is_bgra:
                # B8G8R8A8_UNORM stores bytes [B,G,R,A]: exchange bytes
                # 0/2 of every attachment-0 word (covered and clear
                # alike) now that blend/mask have run in logical RGBA
                # order.
                exp_img = [((w & 0xFF00FF00) | ((w >> 16) & 0xFF) |
                            ((w & 0xFF) << 16)) for w in exp_img]
            W(TP_CHECK, CK_APR, CW * CH, rb_off)
            for j in range(CW * CH):
                rec(EK_APRCHK, rb_off + 4 * j, exp_img[j],
                    exp_img[j], 0)
            note('readback gate: %d words, %d tri px (0x%08x), %d clear'
                 % (CW * CH, len(cov), tri_w, CW * CH - len(cov)))
        if is_mrt:
            # mrt attachment-1 readback gate: rb3 holds the second colour
            # attachment (img2, colour aspectMask=1) — exp_img2 is the
            # R<->B byte-permute of exp_img (fs_mrt o1 = swap(o0)).
            rst3_, _rs3, rbe3 = fm.resolve(X['rb3'], KIND['VkBuffer'])
            rb3_off = tm.blobs[RES_BLOB0 + 7]['base_w'] << 2
            W(TP_CHECK, CK_APR, CW * CH, rb3_off)
            for j in range(CW * CH):
                rec(EK_APRCHK, rb3_off + 4 * j,
                    exp_img2[j], exp_img2[j], 0)
            note('mrt att1 readback gate: %d words'
                 % (CW * CH,))
        if is_mrt3:
            # mrt3 attachment-2 readback gate: rb4 holds the third colour
            # attachment (img3, colour aspectMask=1) — exp_img3 is the
            # [G,B,R,A] rotation byte-permute of exp_img (fs_mrt3 o2).
            rst4_, _rs4, rbe4 = fm.resolve(X['rb4'], KIND['VkBuffer'])
            rb4_off = tm.blobs[RES_BLOB0 + 11]['base_w'] << 2
            W(TP_CHECK, CK_APR, CW * CH, rb4_off)
            for j in range(CW * CH):
                rec(EK_APRCHK, rb4_off + 4 * j,
                    exp_img3[j], exp_img3[j], 0)
            note('mrt3 att2 readback gate: %d words'
                 % (CW * CH,))
        if is_mrt4:
            # mrt4 attachment-3 readback gate: rb5 holds the fourth colour
            # attachment (img4, colour aspectMask=1) — exp_img4 is the
            # [A,B,G,R] full-reversal byte-permute of exp_img (fs_mrt4 o3).
            rst5_, _rs5, rbe5 = fm.resolve(X['rb5'], KIND['VkBuffer'])
            rb5_off = tm.blobs[RES_BLOB0 + 13]['base_w'] << 2
            W(TP_CHECK, CK_APR, CW * CH, rb5_off)
            for j in range(CW * CH):
                rec(EK_APRCHK, rb5_off + 4 * j,
                    exp_img4[j], exp_img4[j], 0)
            note('mrt4 att3 readback gate: %d words'
                 % (CW * CH,))
        if is_mrt8:
            # mrt8 attachments 4..7 readback gates: rb6..rb9 hold colour
            # attachments img5..img8 — exp_img5..8 are the fs_mrt8 o4..o7
            # channel permutations of exp_img.  Blob slots are the rbmem
            # ids bound above (+15/+19/+21/+23).
            for _att, _rb, _ex, _sl in (
                    (4, X['rb6'], exp_img5, 15),
                    (5, X['rb7'], exp_img6, 19),
                    (6, X['rb8'], exp_img7, 21),
                    (7, X['rb9'], exp_img8, 23)):
                _rst, _rs, _rbe = fm.resolve(_rb, KIND['VkBuffer'])
                _off = tm.blobs[RES_BLOB0 + _sl]['base_w'] << 2
                W(TP_CHECK, CK_APR, CW * CH, _off)
                for j in range(CW * CH):
                    rec(EK_APRCHK, _off + 4 * j, _ex[j], _ex[j], 0)
                note('mrt8 att%d readback gate: %d words'
                     % (_att, CW * CH))
        if is_ds:
            # depth/depth-stencil readback gate: rb2 holds the attachment
            # copied with aspectMask=2 — D32_SFLOAT raw f32 words, the
            # packed {stencil,depth_unorm24} word for D24S8, or D16_UNORM
            # u16 pairs packed two-per-word for d16 sessions
            rst2_, _rs2, rbe2 = fm.resolve(X['rb2'], KIND['VkBuffer'])
            rb2_off = tm.blobs[RES_BLOB0 + 5]['base_w'] << 2
            _expd = exp_ds if is_stencil else exp_depth
            if is_d16:
                # D16_UNORM stores cl_f32_u16(depth), 2 B/px; packed rows
                # -> CW*CH/2 words, word k = u16[2k] | u16[2k+1]<<16 with
                # pixels in row-major order (CW*CH is even for gpos).
                _u16 = [cl_f32_u16(w) for w in _expd]
                W(TP_CHECK, CK_APR, CW * CH // 2, rb2_off)
                for k in range(CW * CH // 2):
                    _w16 = _u16[2 * k] | (_u16[2 * k + 1] << 16)
                    rec(EK_APRCHK, rb2_off + 4 * k, _w16, _w16, 0)
            else:
                W(TP_CHECK, CK_APR, CW * CH, rb2_off)
                for j in range(CW * CH):
                    rec(EK_APRCHK, rb2_off + 4 * j,
                        _expd[j], _expd[j], 0)
            note('depth readback gate: %d words, %d cov px'
                 % (CW * CH, len(cov)))

        seg_c = [
            ('vkDestroyFence', dict(device=X['dev'], fence=X['fen'])),
            ('vkDestroyBuffer', dict(device=X['dev'], buffer=X['rb'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['rmem'])),
            ('vkDestroyBuffer', dict(device=X['dev'], buffer=X['vb'])),
        ] + ([
            ('vkDestroyDescriptorPool', dict(device=X['dev'],
                                             descriptorPool=X['dp'])),
            ('vkDestroyDescriptorSetLayout', dict(
                device=X['dev'], descriptorSetLayout=X['dsl'])),
        ] if (has_fs_buffer or is_tex) else []) + ([
            ('vkDestroyBuffer', dict(device=X['dev'], buffer=X['ubo'])),
        ] if has_fs_buffer else []) + ([
            ('vkDestroyImageView', dict(device=X['dev'],
                                        imageView=X['tview'])),
            ('vkDestroySampler', dict(device=X['dev'], sampler=X['smp'])),
            ('vkDestroyImage', dict(device=X['dev'], image=X['timg'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['tmem'])),
        ] if is_tex else []) + [
            ('vkFreeMemory', dict(device=X['dev'], memory=X['vmem'])),
            ('vkDestroyPipeline', dict(device=X['dev'],
                                       pipeline=X['gp'])),
            ('vkDestroyPipelineLayout', dict(
                device=X['dev'], pipelineLayout=X['pl'])),
            ('vkDestroyShaderModule', dict(device=X['dev'],
                                           shaderModule=X['sm_fs'])),
            ('vkDestroyShaderModule', dict(device=X['dev'],
                                           shaderModule=X['sm_vs'])),
            ('vkDestroyFramebuffer', dict(device=X['dev'],
                                          framebuffer=X['fb'])),
            ('vkDestroyRenderPass', dict(device=X['dev'],
                                         renderPass=X['rp'])),
            ('vkDestroyImageView', dict(device=X['dev'],
                                        imageView=X['view'])),
            ('vkDestroyImage', dict(device=X['dev'], image=X['img'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['imem'])),
        ] + ([
            ('vkDestroyBuffer', dict(device=X['dev'], buffer=X['rb2'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['rb2mem'])),
            ('vkDestroyImageView', dict(device=X['dev'],
                                        imageView=X['dview'])),
            ('vkDestroyImage', dict(device=X['dev'], image=X['dimg'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['dmem'])),
        ] if is_ds else []) + ([
            # mrt attachment-1 teardown: rb3 buffer+mem, view2, img2+imem2
            ('vkDestroyBuffer', dict(device=X['dev'], buffer=X['rb3'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['rb3mem'])),
            ('vkDestroyImageView', dict(device=X['dev'],
                                        imageView=X['view2'])),
            ('vkDestroyImage', dict(device=X['dev'], image=X['img2'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['imem2'])),
        ] if is_mrt else []) + ([
            # mrt3 attachment-2 teardown: rb4 buffer+mem, view3, img3+imem3
            ('vkDestroyBuffer', dict(device=X['dev'], buffer=X['rb4'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['rb4mem'])),
            ('vkDestroyImageView', dict(device=X['dev'],
                                        imageView=X['view3'])),
            ('vkDestroyImage', dict(device=X['dev'], image=X['img3'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['imem3'])),
        ] if is_mrt3 else []) + ([
            # mrt4 attachment-3 teardown: rb5 buffer+mem, view4, img4+imem4
            ('vkDestroyBuffer', dict(device=X['dev'], buffer=X['rb5'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['rb5mem'])),
            ('vkDestroyImageView', dict(device=X['dev'],
                                        imageView=X['view4'])),
            ('vkDestroyImage', dict(device=X['dev'], image=X['img4'])),
            ('vkFreeMemory', dict(device=X['dev'], memory=X['imem4'])),
        ] if is_mrt4 else []) + (
            _att8_td('rb6', 'rb6mem', 'view5', 'img5', 'imem5') +
            _att8_td('rb7', 'rb7mem', 'view6', 'img6', 'imem6') +
            _att8_td('rb8', 'rb8mem', 'view7', 'img7', 'imem7') +
            _att8_td('rb9', 'rb9mem', 'view8', 'img8', 'imem8')
            if is_mrt8 else []) + [
            ('vkDestroyCommandPool', dict(device=X['dev'],
                                          commandPool=X['cp'])),
            ('vkDestroyDevice', dict(device=X['dev'])),
            ('vkDestroyInstance', dict(instance=X['inst'])),
        ]
        note("B'' segment C: teardown")
        run_batches(compile_cmds(seg_c))
        check_live()

        W(TP_END)
        insts = []
        for (name, a), (_n, out) in zip(rep_q, tm.exec_log):
            assert name == _n, '%s vs %s' % (name, _n)
            insts.append({'cmd': name, 'i': len(insts), 'targs': a,
                          'rep': out['rep'], 'result': out['result'],
                          'ty': supported[name], 'exec_w': []})
        doc['reply_insts'] = insts
        return tape, exp, doc

    # ------------------------------------------------------------------ #
    # Phase B: increment-3 session through ring0                             #
    # ------------------------------------------------------------------ #
    I = {k: 0x4000_0000_1000 + i * 0x1000_0001 for i, k in enumerate(
        ('inst', 'pd', 'dev', 'queue', 'mem', 'buf', 'img', 'sm', 'dsl',
         'pl', 'pipe', 'dp', 'ds', 'cp', 'cb', 'fen'))}

    def st(tyname, **kw):
        a = gen.gen_struct(model.reg.type_table[tyname])
        a.update(kw)
        return a

    session = [
        ('vkCreateInstance', dict(pInstance=I['inst'])),
        ('vkEnumeratePhysicalDevices', dict(
            instance=I['inst'], pPhysicalDeviceCount=1,
            pPhysicalDevices=[I['pd']])),
        ('vkGetPhysicalDeviceProperties', dict(
            physicalDevice=I['pd'],
            pProperties=st('VkPhysicalDeviceProperties'))),
        ('vkGetPhysicalDeviceProperties2', dict(
            physicalDevice=I['pd'],
            pProperties=st('VkPhysicalDeviceProperties2',
                           pNext=[st('VkPhysicalDeviceSubgroup'
                                     'Properties')]))),
        ('vkGetPhysicalDeviceMemoryProperties2', dict(
            physicalDevice=I['pd'],
            pMemoryProperties=st(
                'VkPhysicalDeviceMemoryProperties2'))),
        ('vkCreateDevice', dict(
            physicalDevice=I['pd'],
            pCreateInfo=st(
                'VkDeviceCreateInfo', queueCreateInfoCount=1,
                pQueueCreateInfos=[st(
                    'VkDeviceQueueCreateInfo', queueFamilyIndex=0,
                    queueCount=1, pQueuePriorities=[0x3F800000])],
                pEnabledFeatures=None, enabledExtensionCount=0,
                ppEnabledExtensionNames=[], enabledLayerCount=0,
                ppEnabledLayerNames=[]),
            pDevice=I['dev'])),
        ('vkGetDeviceQueue', dict(
            device=I['dev'], queueFamilyIndex=0, queueIndex=0,
            pQueue=I['queue'])),
        ('vkAllocateMemory', dict(
            device=I['dev'],
            pAllocateInfo=st('VkMemoryAllocateInfo',
                             allocationSize=0x40000,
                             memoryTypeIndex=1, pNext=[]),
            pMemory=I['mem'])),
        ('vkCreateBuffer', dict(
            device=I['dev'],
            pCreateInfo=st('VkBufferCreateInfo', size=4096, usage=0x61,
                           sharingMode=0, queueFamilyIndexCount=0,
                           pQueueFamilyIndices=[]),
            pBuffer=I['buf'])),
        ('vkGetBufferMemoryRequirements', dict(
            device=I['dev'], buffer=I['buf'],
            pMemoryRequirements=st('VkMemoryRequirements'))),
        ('vkBindBufferMemory', dict(
            device=I['dev'], buffer=I['buf'], memory=I['mem'],
            memoryOffset=0)),
        ('vkGetMemoryResourcePropertiesMESA', dict(
            device=I['dev'], resourceId=RES_RING0,
            pMemoryResourceProperties=st(
                'VkMemoryResourcePropertiesMESA'))),
        # transport interlude 1: seqno commands on ring0
        ('vkSubmitVirtqueueSeqnoMESA',
         dict(ring=RING0_H, seqno=0x3000)),
        ('vkWaitVirtqueueSeqnoMESA', dict(seqno=0)),
        ('vkWaitRingSeqnoMESA', dict(ring=RING0_H, seqno=0)),
        ('vkCreateShaderModule', dict(
            device=I['dev'],
            pCreateInfo=st('VkShaderModuleCreateInfo',
                           codeSize=SPV_SESSION_B,
                           pCode=SPV_SESSION),
            pShaderModule=I['sm'])),
        ('vkCreateDescriptorSetLayout', dict(
            device=I['dev'],
            pCreateInfo=st(
                'VkDescriptorSetLayoutCreateInfo', bindingCount=1,
                pBindings=[st(
                    'VkDescriptorSetLayoutBinding', binding=0,
                    descriptorType=7, descriptorCount=1,
                    stageFlags=0x20, pImmutableSamplers=[])]),
            pSetLayout=I['dsl'])),
        ('vkCreatePipelineLayout', dict(
            device=I['dev'],
            pCreateInfo=st('VkPipelineLayoutCreateInfo',
                           setLayoutCount=1, pSetLayouts=[I['dsl']],
                           pushConstantRangeCount=0,
                           pPushConstantRanges=[]),
            pPipelineLayout=I['pl'])),
        ('vkCreateComputePipelines', dict(
            device=I['dev'], pipelineCache=0, createInfoCount=1,
            pCreateInfos=[st(
                'VkComputePipelineCreateInfo',
                stage=st('VkPipelineShaderStageCreateInfo',
                         stage=0x20, module=I['sm'], pName='main',
                         pSpecializationInfo=None),
                layout=I['pl'], basePipelineHandle=0,
                basePipelineIndex=0)],
            pPipelines=[I['pipe']])),
        ('vkCreateDescriptorPool', dict(
            device=I['dev'],
            pCreateInfo=st('VkDescriptorPoolCreateInfo', maxSets=1,
                           poolSizeCount=1,
                           pPoolSizes=[st('VkDescriptorPoolSize', type=7,
                                          descriptorCount=1)]),
            pDescriptorPool=I['dp'])),
        ('vkAllocateDescriptorSets', dict(
            device=I['dev'],
            pAllocateInfo=st('VkDescriptorSetAllocateInfo',
                             descriptorPool=I['dp'],
                             descriptorSetCount=1,
                             pSetLayouts=[I['dsl']]),
            pDescriptorSets=[I['ds']])),
        ('vkUpdateDescriptorSets', dict(
            device=I['dev'], descriptorWriteCount=1,
            pDescriptorWrites=[st(
                'VkWriteDescriptorSet', dstSet=I['ds'], dstBinding=0,
                dstArrayElement=0, descriptorCount=1, descriptorType=7,
                pImageInfo=[], pTexelBufferView=[],
                pBufferInfo=[st('VkDescriptorBufferInfo',
                                buffer=I['buf'], offset=0,
                                range=4096)])],
            descriptorCopyCount=0, pDescriptorCopies=[])),
        ('vkCreateCommandPool', dict(
            device=I['dev'],
            pCreateInfo=st('VkCommandPoolCreateInfo',
                           queueFamilyIndex=0),
            pCommandPool=I['cp'])),
        ('vkAllocateCommandBuffers', dict(
            device=I['dev'],
            pAllocateInfo=st('VkCommandBufferAllocateInfo',
                             commandPool=I['cp'], level=0,
                             commandBufferCount=1),
            pCommandBuffers=[I['cb']])),
        ('vkBeginCommandBuffer', dict(
            commandBuffer=I['cb'],
            pBeginInfo=st('VkCommandBufferBeginInfo', flags=0,
                          pInheritanceInfo=None))),
        ('vkCmdBindPipeline', dict(
            commandBuffer=I['cb'], pipelineBindPoint=1,
            pipeline=I['pipe'])),
        ('vkCmdBindDescriptorSets', dict(
            commandBuffer=I['cb'], pipelineBindPoint=1, layout=I['pl'],
            firstSet=0, descriptorSetCount=1, pDescriptorSets=[I['ds']],
            dynamicOffsetCount=0, pDynamicOffsets=[])),
        ('vkCmdDispatch', dict(
            commandBuffer=I['cb'], groupCountX=1, groupCountY=1,
            groupCountZ=1)),
        ('vkEndCommandBuffer', dict(commandBuffer=I['cb'])),
        ('vkCreateFence', dict(
            device=I['dev'],
            pCreateInfo=st('VkFenceCreateInfo', flags=0),
            pFence=I['fen'])),
        ('vkQueueSubmit', dict(
            queue=I['queue'], submitCount=1,
            pSubmits=[st('VkSubmitInfo', waitSemaphoreCount=0,
                         pWaitSemaphores=[], pWaitDstStageMask=[],
                         commandBufferCount=1, pCommandBuffers=[I['cb']],
                         signalSemaphoreCount=0,
                         pSignalSemaphores=[])],
            fence=I['fen'])),
        ('vkDeviceWaitIdle', dict(device=I['dev'])),
        ('vkWaitForFences', dict(
            device=I['dev'], fenceCount=1, pFences=[I['fen']],
            waitAll=1, timeout=0xFFFFFFFFFFFFFFFF)),
        ('vkGetFenceStatus', dict(device=I['dev'], fence=I['fen'])),
    ]
    # teardown happens through the ring too (RETIRE through the transport)
    teardown = [
        ('vkDestroyFence', dict(device=I['dev'], fence=I['fen'])),
        ('vkFreeCommandBuffers', dict(
            device=I['dev'], commandPool=I['cp'], commandBufferCount=1,
            pCommandBuffers=[I['cb']])),
        ('vkDestroyCommandPool', dict(device=I['dev'],
                                      commandPool=I['cp'])),
        ('vkFreeDescriptorSets', dict(
            device=I['dev'], descriptorPool=I['dp'],
            descriptorSetCount=1, pDescriptorSets=[I['ds']])),
        ('vkDestroyDescriptorPool', dict(device=I['dev'],
                                         descriptorPool=I['dp'])),
        ('vkDestroyPipeline', dict(device=I['dev'], pipeline=I['pipe'])),
        ('vkDestroyPipelineLayout', dict(device=I['dev'],
                                         pipelineLayout=I['pl'])),
        ('vkDestroyDescriptorSetLayout', dict(
            device=I['dev'], descriptorSetLayout=I['dsl'])),
        ('vkDestroyShaderModule', dict(device=I['dev'],
                                       shaderModule=I['sm'])),
        ('vkDestroyBuffer', dict(device=I['dev'], buffer=I['buf'])),
        ('vkFreeMemory', dict(device=I['dev'], memory=I['mem'])),
        ('vkDestroyDevice', dict(device=I['dev'])),
        ('vkDestroyInstance', dict(instance=I['inst'])),
    ]
    session = session + teardown

    # ring1: extra region + WriteRingExtra coverage (before batches)
    note('B0 SUBMIT_3D[vkCreateRingMESA ring1 +extra 256]')
    rc1 = vk('vkCreateRingMESA', ring=RING1_H,
             pCreateInfo={'_ty': None,
                          'sType': 'VK_STRUCTURE_TYPE_RING_CREATE_INFO'
                                   '_MESA',
                          'pNext': [mon], 'flags': 0,
                          'resourceId': RES_RING1, 'offset': 0,
                          'size': RING1_SIZE, 'idleTimeout': IDLE_TO,
                          'headOffset': RING_HEAD_OFF,
                          'tailOffset': RING_TAIL_OFF,
                          'statusOffset': RING_STATUS_OFF,
                          'bufferOffset': RING_BUF_OFF, 'bufferSize': 4096,
                          'extraOffset': RING_BUF_OFF + 4096,
                          'extraSize': 256})
    assert not execbuf(rc1), 'ring1 create failed'
    r1 = tm.rings[tm.ring_of[(CTX_ID, RING1_H)]]
    ring_bind_guest(r1['slot'])

    note('B: session through ring0, batches wrap the 4 KiB buffer')
    r = tm.rings[r0['slot']]
    cmds_words = [(n, k) + vka(n, **k) for n, k in session]

    # reply-window sizing: replay the session once on a scratch
    # FrontModel so each SetReply slot covers the command's real reply
    # size — a fixed stride lets the long property replies overwrite
    # the next window (the guest owns the window layout)
    dry = FrontModel(model, asm)
    dry.ctx = CTX_ID
    sized = []
    for (name, kw, w, a) in cmds_words:
        drec = sim.run(w)
        nb = len(dry.step(name, None, w, drec, rep_sim, ses)['rep']) * 4
        sized.append((name, kw, w, a, nb))
    cmds_words = sized

    batch_no = 0
    i = 0
    n = len(cmds_words)
    rep_q = []
    seek_used = False
    # ring bytes per batch must stay under buf_size or the wrap
    # clobbers undrained commands; the reply preamble (SetReply +
    # conditional Seek) counts toward a replying command's cost
    sw4 = len(vk('vkSetReplyCommandStreamMESA',
                 pStream={'_ty': None, 'resourceId': RES_REPLY,
                          'offset': 0, 'size': 0}))
    sk4 = len(vk('vkSeekReplyCommandStreamMESA', position=0))
    while i < n:
        # assemble a batch that fits the ring buffer with its reply
        # preambles included (guest keeps space headroom)
        batch = []
        bw = 0
        # §12.3 5b: never let the reply blob wrap inside one batch —
        # a wrapped window clobbers a reply before its flush check
        # runs, so a replying command that would wrap starts the next
        # batch instead (Seek-to-0 lands it at offset 0 there).
        rp_proj = tm.rep_cursor
        sk_proj = seek_used
        while i < n:
            name, kw, w, a, nb = cmds_words[i]
            cost = len(w)
            replies = bool(model.cmd_info[name]['act']['flags'] & 1)
            if replies:
                cost += sw4 + sk4
            if batch and (bw + cost) * 4 > r['buf_size'] - 128:
                break
            if replies and batch:
                stw = max(512, (nb + 63) & ~63)
                if not sk_proj and batch_no >= 1:
                    stw += 64
                if rp_proj + stw > REPLY_SIZE:
                    break
            batch.append(cmds_words[i])
            bw += cost
            if replies:
                stw = max(512, (nb + 63) & ~63)
                if not sk_proj and batch_no >= 1:
                    stw += 64
                    sk_proj = True
                if rp_proj + stw > REPLY_SIZE:
                    rp_proj = 0
                rp_proj += stw
            i += 1
        if batch_no >= 1:
            # park the ring, check IDLE, then notify with the submit
            delay(IDLE_TO * 2)
            wait_idle(r['slot'], RING_IDLE)
        for (name, kw, w, a, nb) in batch:
            replies = bool(model.cmd_info[name]['act']['flags'] & 1)
            if replies:
                rep_q.append((name, a))
                stride = max(512, (nb + 63) & ~63)
                if not seek_used and batch_no >= 1:
                    stride += 64     # one explicit SeekReply, below
                rp = tm.rep_cursor
                if rp + stride > REPLY_SIZE:
                    ring_put(r, vk('vkSeekReplyCommandStreamMESA',
                                   position=0))
                    tm.rep_cursor = rp = 0
                ring_put(r, vk('vkSetReplyCommandStreamMESA',
                               pStream={'_ty': None,
                                        'resourceId': RES_REPLY,
                                        'offset': rp,
                                        'size': REPLY_SIZE - rp}))
                if not seek_used and batch_no >= 1:
                    # positive SeekReply coverage: land this reply 64
                    # bytes into its window
                    ring_put(r, vk('vkSeekReplyCommandStreamMESA',
                                   position=64))
                    seek_used = True
            ring_put(r, w)
            if replies:
                tm.rep_cursor += stride
        tail_store(r)
        if batch_no >= 1:
            # driver sees IDLE -> vkNotifyRingMESA via execbuffer
            nf = vk('vkNotifyRingMESA', ring=RING0_H,
                    seqno=r['cur'], flags=0)
            execbuf(nf)
        tm.drain_ring(r, fm, ses, log)
        wait_head(r['slot'])
        flush_replies()
        batch_no += 1

    # WriteRingExtra positive on ring1 (sent through ring0)
    note('B+ WriteRingExtra ring1 offset 0 via ring0')
    ring_put(r, vk('vkWriteRingExtraMESA', ring=RING1_H, offset=0,
                   value=0xDEADBEEF))
    tail_store(r)
    tm.drain_ring(r, fm, ses, log)
    wait_head(r['slot'])
    check_extra(r1['slot'], 0)
    flush_replies()

    # ExecuteCommandStreams positive: two commands in the exec blob
    note('B+ ExecuteCommandStreams via exec blob window')
    sw2 = vk('vkSetReplyCommandStreamMESA',
             pStream={'_ty': None, 'resourceId': RES_REPLY,
                      'offset': tm.rep_cursor,
                      'size': REPLY_SIZE - tm.rep_cursor})
    g2, g2a = vka('vkGetBufferMemoryRequirements', device=I['dev'],
                  buffer=I['buf'],
                  pMemoryRequirements=st('VkMemoryRequirements'))
    rep_q.append(('vkGetBufferMemoryRequirements', g2a))
    exec_stream = sw2 + g2
    apw(tm.blobs[RES_EXEC]['base_w'] << 2, exec_stream)
    exw = vk('vkExecuteCommandStreamsMESA',
             streamCount=1,
             pStreams=[{'_ty': None, 'resourceId': RES_EXEC,
                        'offset': 0, 'size': len(exec_stream) * 4}],
             pReplyPositions=[0],
             dependencyCount=0, pDependencies=[], flags=0)
    ring_put(r, exw)
    tail_store(r)
    tm.drain_ring(r, fm, ses, log)
    wait_head(r['slot'])
    flush_replies()
    tm.rep_cursor += 512
    check_live()

    # ------------------------------------------------------------------ #
    # Phase C: negative arms                                                 #
    # ------------------------------------------------------------------ #
    note('C1 CTX_CREATE context_init=5 -> ERR_INVALID_PARAMETER')
    submit(VG_CTX_CREATE, [4, 5] + name_words, ctx=7,
           exp_type=VG_ERR_PARAM)

    # §7b/5a-ii: blob_id != 0 resolves a VkDeviceMemory object; id 1 is
    # unknown here -> ERR_RID
    note('C2 CREATE_BLOB blob_id=1 unknown mem -> ERR_RID')
    submit(VG_RESOURCE_CREATE_BLOB,
           [200, VG_BLOB_HOST3D, VG_BLOB_MAPPABLE, 0, 1, 0,
            4096, 0], ctx=CTX_ID, exp_type=VG_ERR_RESOURCE)

    note('C3 unknown ctrl type -> ERR_UNSPEC')
    submit(0x0999, [0, 0], exp_type=VG_ERR_UNSPEC)

    note('C4 SUBMIT_3D size > payload -> ERR_UNSPEC')
    # request hdr says size=64 but the desc ends after the 8-word struct
    req = vg_hdr(VG_SUBMIT_3D, 0, 0, CTX_ID, 0) + [64, 0]
    memw(GREQ, req)
    resp_addr = GRESP + resp_n[0] * 0x100
    resp_n[0] += 1
    chain([(GREQ, len(req) * 4, 0), (resp_addr, 24, 1)],
          0, 0, CTX_ID, 0, VG_ERR_UNSPEC, [], len(req) * 4 + 24)

    note('C5 ring2: decode fault -> FATAL, head stops')
    rc2 = vk('vkCreateRingMESA', ring=RING2_H,
             pCreateInfo={'_ty': None,
                          'sType': 'VK_STRUCTURE_TYPE_RING_CREATE_INFO'
                                   '_MESA',
                          'pNext': [mon], 'flags': 0,
                          'resourceId': RES_RING1, 'offset': 0,
                          'size': RING1_SIZE, 'idleTimeout': IDLE_TO,
                          'headOffset': RING_HEAD_OFF,
                          'tailOffset': RING_TAIL_OFF,
                          'statusOffset': RING_STATUS_OFF,
                          'bufferOffset': RING_BUF_OFF, 'bufferSize': 4096,
                          'extraOffset': RING_BUF_OFF + 4096,
                          'extraSize': 256})
    # destroy ring1 first so slot frees for the negative-arm rings
    dr1 = vk('vkDestroyRingMESA', ring=RING1_H)
    assert not execbuf(dr1), 'ring1 destroy failed'
    assert not execbuf(rc2), 'ring2 create failed'
    r2 = tm.rings[tm.ring_of[(CTX_ID, RING2_H)]]
    ring_bind_guest(r2['slot'])
    W(TP_CHECK, CK_STATUS, r2['slot'], 0)
    rec(EK_STATUS, r2['slot'], RING_ALIVE)

    # good command then a corrupt one (bad sType) then a tail command
    good = vk('vkWaitRingSeqnoMESA', ring=RING2_H, seqno=0)
    bad = list(vk('vkGetBufferMemoryRequirements', device=I['dev'],
                  buffer=I['buf'],
                  pMemoryRequirements=st('VkMemoryRequirements')))
    bad[0] = 0x0000DEAD            # unknown command type -> decode fault
    tailcmd = vk('vkWaitRingSeqnoMESA', ring=RING2_H, seqno=0)
    ring_put(r2, good)
    exp_head = len(good) * 4
    ring_put(r2, bad)
    ring_put(r2, tailcmd)
    tail_store(r2)
    tm.drain_ring(r2, fm, ses, log)
    # head must stop at the faulting command; the tape checks are
    # zero-time so wait for the drain to publish head, then FATAL
    wait_head(r2['slot'])
    wait_status(r2['slot'], RING_FATAL, RING_FATAL)
    note('ring2 FATAL head=%d' % r2['head'])

    note('C6 ring3: nested ExecuteCommandStreams -> FATAL')
    dr2 = vk('vkDestroyRingMESA', ring=RING2_H)
    assert not execbuf(dr2), 'ring2 destroy failed'
    rc3 = vk('vkCreateRingMESA', ring=RING3_H,
             pCreateInfo={'_ty': None,
                          'sType': 'VK_STRUCTURE_TYPE_RING_CREATE_INFO'
                                   '_MESA',
                          'pNext': [mon], 'flags': 0,
                          'resourceId': RES_RING1, 'offset': 0,
                          'size': RING1_SIZE, 'idleTimeout': IDLE_TO,
                          'headOffset': RING_HEAD_OFF,
                          'tailOffset': RING_TAIL_OFF,
                          'statusOffset': RING_STATUS_OFF,
                          'bufferOffset': RING_BUF_OFF, 'bufferSize': 4096,
                          'extraOffset': RING_BUF_OFF + 4096,
                          'extraSize': 256})
    assert not execbuf(rc3), 'ring3 create failed'
    r3 = tm.rings[tm.ring_of[(CTX_ID, RING3_H)]]
    ring_bind_guest(r3['slot'])
    # exec blob holds a nested ExecuteCommandStreamsMESA command
    nested = vk('vkExecuteCommandStreamsMESA',
                streamCount=1,
                pStreams=[{'_ty': None, 'resourceId': RES_EXEC,
                           'offset': 0, 'size': 8}],
                pReplyPositions=[0],
                dependencyCount=0, pDependencies=[], flags=0)
    apw(tm.blobs[RES_EXEC]['base_w'] << 2, nested)
    outer = vk('vkExecuteCommandStreamsMESA',
               streamCount=1,
               pStreams=[{'_ty': None, 'resourceId': RES_EXEC,
                          'offset': 0, 'size': len(nested) * 4}],
               pReplyPositions=[0],
               dependencyCount=0, pDependencies=[], flags=0)
    ring_put(r3, outer)
    tail_store(r3)
    tm.drain_ring(r3, fm, ses, log)
    # head never advances (fault at the outer command): wait on the
    # FATAL status bit for the drain to complete, then check head
    wait_status(r3['slot'], RING_FATAL, RING_FATAL)
    W(TP_CHECK, CK_HEAD, r3['slot'], 0)
    rec(EK_HEAD, r3['slot'], 0)
    dr3 = vk('vkDestroyRingMESA', ring=RING3_H)
    assert not execbuf(dr3), 'ring3 destroy failed'
    note('ring3 nested-exec FATAL, destroyed')

    # ------------------------------------------------------------------ #
    # Phase D: teardown                                                      #
    # ------------------------------------------------------------------ #
    note('D RESOURCE_UNREF exec blob, CTX_DESTROY ctx=4 -> live 0')
    eb = tm.blobs.pop(RES_EXEC)
    tm.ap_free(eb['base_w'], EXEC_SIZE)
    submit(VG_RESOURCE_UNREF, [RES_EXEC, 0], ctx=CTX_ID,
           exp_type=VG_RESP_NODATA)
    # blob-owned pages drain only through UNREF (CTX_DESTROY does not
    # free them); ring0's blob goes last, after the ring dies
    for rid in (RES_REPLY, RES_RING1, RES_RELOC):
        b = tm.blobs.pop(rid)
        tm.ap_free(b['base_w'], b['size'])
        submit(VG_RESOURCE_UNREF, [rid, 0], ctx=CTX_ID,
               exp_type=VG_RESP_NODATA)
    dr0 = vk('vkDestroyRingMESA', ring=RING0_H)
    assert not execbuf(dr0), 'ring0 destroy failed'
    b = tm.blobs.pop(RES_RING0)
    tm.ap_free(b['base_w'], b['size'])
    submit(VG_RESOURCE_UNREF, [RES_RING0, 0], ctx=CTX_ID,
           exp_type=VG_RESP_NODATA)
    submit(VG_CTX_DESTROY, [], ctx=CTX_ID, exp_type=VG_RESP_NODATA)
    # model ctx destroy: RESET_CTX retires every ctx-4 entry
    tm.blobs.clear()
    tm.ctxs.clear()
    fm.reset_ctx(CTX_ID)
    check_live()
    note('teardown complete')

    W(TP_END)
    # pair golden replies with their commands for the Mesa decode harness
    insts = []
    for (name, a), (_n, out) in zip(rep_q, tm.exec_log):
        assert name == _n, '%s vs %s' % (name, _n)
        insts.append({'cmd': name, 'i': len(insts), 'targs': a,
                      'rep': out['rep'], 'result': out['result'],
                      'ty': supported[name], 'exec_w': []})
    doc['reply_insts'] = insts
    assert len(tm.exec_log) == len(rep_q),         'reply pairing: %d != %d' % (len(tm.exec_log), len(rep_q))
    if carry is not None:
        carry['gens'] = list(fm.gens)
        carry['freestk'] = list(fm.freestk)
        carry['bump'] = fm.bump
    return tape, exp, doc


def write_transport(name, tape, exp, doc):
    """Emit NAME.hex (tape), NAME.exp (8-word records), NAME.json."""
    hex_lines = []
    for i, w in enumerate(tape):
        hex_lines.append('%08X' % w)
    exp_lines = []
    for r in exp:
        exp_lines += ['%08X' % (v & 0xFFFFFFFF) for v in r]
    exp_lines += ['FFFFFFFF', 'FFFFFFFF']
    VEC_DIR.mkdir(parents=True, exist_ok=True)
    (VEC_DIR / (name + '.hex')).write_text(
        '\n'.join(hex_lines) + '\n', encoding='utf-8')
    (VEC_DIR / (name + '.exp')).write_text(
        '\n'.join(exp_lines) + '\n', encoding='utf-8')
    import json as _json
    jdoc = {'steps': doc['steps'], 'log': doc['log'],
            'tape_words': len(tape), 'exp_records': len(exp)}
    if doc.get('note'):
        jdoc['note'] = doc['note']
    (VEC_DIR / (name + '.json')).write_text(
        _json.dumps(jdoc, indent=1), encoding='utf-8')
    print('transport: %d tape words, %d exp records, %d steps'
          % (len(tape), len(exp), len(doc['steps'])))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--selftest', action='store_true')
    ap.add_argument('--vectors', nargs=2, metavar=('NAME', 'SEED'))
    ap.add_argument('--reply-vectors', nargs=2, metavar=('NAME', 'SEED'))
    ap.add_argument('--session', nargs=2, metavar=('NAME', 'SEED'))
    ap.add_argument('--payfull-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='session variant for the ObjPay-FULL arm; '
                         'pair with --paywords N (default 512)')
    ap.add_argument('--bindfull-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='§12.3 3d-d bind-time ALLOC_HI-FULL arm: two '
                         'guest-window-filling binds succeed, the '
                         'third fails VK_ERROR_OUT_OF_DEVICE_MEMORY')
    ap.add_argument('--cbfull-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='CbBufs=16 exhaustion arm: the 17th '
                         'vkAllocateCommandBuffers fails OOM and a '
                         'submit referencing the phantom handle '
                         'replies VK_ERROR_UNKNOWN with no executor '
                         'push (no fence armed)')
    ap.add_argument('--qry-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='vkGetQueryPoolResults (ctype 49) directed '
                         'arm: an all-unavailable occlusion pool '
                         'replies VK_NOT_READY with a zeroed REXBUF '
                         'record payload (64-bit and '
                         'WITH_AVAILABILITY variants)')
    ap.add_argument('--qry2-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='vkGetQueryPoolResults populated-slot arm: a '
                         'submitted command buffer stamps query slots '
                         '(timestamp WriteTimestamp + occlusion '
                         'Begin/End), so GETs read real availability '
                         'and counter data')
    ap.add_argument('--bvw-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='vkCreateBufferView/vkDestroyBufferView session: '
                         'kind-9 ALLOC validation arms (bound extent, '
                         'format, geometry, unbound) plus kind-agnostic '
                         'RETIRE destroy')
    ap.add_argument('--varcount-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='DI-H2 variableDescriptorCount session: '
                         'layout binding-flags pNext + per-set actual '
                         'descriptor counts at allocate')
    ap.add_argument('--objslots', type=int, default=None,
                    help='FrontModel ObjTab capacity (default 256); '
                         'raise to the RTL ObjEntries parameter for '
                         'maxconc')
    ap.add_argument('--paywords', type=int, default=512,
                    help='ObjPay word count modelled by --payfull-session')
    ap.add_argument('--transport', nargs=2, metavar=('NAME', 'SEED'))
    ap.add_argument('--probe-sessions', nargs=3,
                    metavar=('TNAME', 'CNAME', 'SHVEC'),
                    help='CVA6 probe pair (3d-d): TNAME transport tape '
                         'then CNAME compute session sharing ObjTab '
                         'generations — the probe runs both on one '
                         'device, so slot reuse shows up as gen bumps')
    ap.add_argument('--compute-session', nargs=2,
                    metavar=('NAME', 'SHVEC'),
                    help='§7b compute-session transport stream; SHVEC is '
                         'a sh_vectors case name (e.g. bufcopy_1)')
    ap.add_argument('--graphics-session', nargs=2,
                    metavar=('NAME', 'SEED'),
                    help='G1c graphics-session transport stream '
                         '(ue_gpos_tri_1: first end-to-end triangle)')
    ap.add_argument('--variant', default='',
                    help='compute-session negative arm: spec, specok, '
                         'modgone, '
                         'lostbuf, baddesc, nopipe, pgfull, badmem, '
                         'bindoob, descoob, updoob, layoutmix, '
                         'deadpool, poolfull, worksink, multiwr, '
                         'xfer_copy, xfer_copy2, xfer_copymix, '
                         'xfer_update, xfer_oob, xfer_oob2, '
                         'xfer_overlap, clear_rgba8_c2, i2i_copy, '
                         'i2i_copy2, i2i_blit, i2i_blit2')
    ap.add_argument('--print', dest='print_cmd', metavar='CMD')
    ap.add_argument('--dump-json', metavar='FILE',
                    help='write every generated instance (args+words) as '
                         'JSON for vn_mesa_diff')
    ap.add_argument('--seed', type=int, default=1)
    ap.add_argument('--count', type=int, default=20)
    args = ap.parse_args()

    _check_uapi()
    profile = tomllib.loads(
        (G.TOOLS / 'vn_device_profile.toml').read_text(encoding='utf-8'))
    model = G.Model(profile)
    names = model.read_command_set(G.TOOLS / 'vn_command_set.txt')
    unfit = model.run(names)
    if unfit:
        print('unfit commands:', unfit, file=sys.stderr)
    model, asm = build_assembly(model)
    sim = Sim(model, asm)
    enc = Enc(model)

    supported = {t.name: t for t in
                 model.gen.supported_types[vkxml.VkType.COMMAND]}

    if args.selftest:
        rng = random.Random(0x5EED)
        gen = ArgGen(model, rng)
        ok = fail = 0
        bad = []
        for name in model.cmd_progs:
            ty = supported[name]
            for i in range(4):
                a = gen.gen_command(name)
                words = enc.command(ty, a)
                rec = sim.run(words)
                if rec['fault'] != 0:
                    fail += 1
                    bad.append((name, i, rec['fault'], rec['fault_mpc']))
                elif rec['words'] != len(words):
                    fail += 1
                    bad.append((name, i, 'leftover %d/%d'
                                % (rec['words'], len(words)),
                                rec['fault_mpc']))
                else:
                    ok += 1
        print('selftest: %d ok, %d faults' % (ok, fail))
        for b in bad[:20]:
            print('  fault %s %s fault=%s mpc=%d' % b)
        return 1 if fail else 0

    if args.print_cmd:
        rng = random.Random(1)
        gen = ArgGen(model, rng)
        a = gen.gen_command(args.print_cmd)
        ty = supported[args.print_cmd]
        words = enc.command(ty, a)
        print(' '.join('%08X' % w for w in words))
        print(fmt_rec(sim.run(words)))
        return 0

    if args.dump_json:
        import json as _json
        rng = random.Random(args.seed)
        gen = ArgGen(model, rng)
        insts = []
        for cmd in model.cmd_progs:
            ty = supported[cmd]
            for i in range(args.count):
                a = gen.gen_command(cmd)
                insts.append({'cmd': cmd, 'i': i,
                              'args': to_jsonable(a),
                              'words': enc.command(ty, a)})
        Path(args.dump_json).write_text(
            _json.dumps(insts), encoding='utf-8')
        print('wrote %d instances to %s' % (len(insts), args.dump_json))
        return 0

    if args.vectors:
        name, seed = args.vectors
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        hex_lines = []
        exp_lines = []
        mut_kinds = ['type', 'stype', 'pnext', 'flags', 'trunc',
                     'handle', 'bound']
        mi = 0
        base = 0

        def emit(tag, words, rec):
            nonlocal base, hex_lines, exp_lines
            # the decoder's stream ports (cs_base_i/cs_addr_o) are 16-bit
            # and the TB loads .exp at word 65536: the tape must fit.
            if base + len(words) > 65536:
                raise RuntimeError(
                    'vector tape exceeds the 64Ki-word decoder stream '
                    'window at %s: reduce --count' % tag)
            hex_lines.append('// %s' % tag)
            hex_lines += ['%08X' % w for w in words]
            exp_lines.append('// %s' % tag)
            exp_lines.append('%08X' % base)
            exp_lines.append('%08X' % len(words))
            exp_lines += ['%08X' % w for w in rec_words(rec)]
            base += len(words)

        order = list(model.cmd_progs)
        for cmd in order:
            ty = supported[cmd]
            for i in range(args.count):
                a = gen.gen_command(cmd)
                words = enc.command(ty, a)
                rec = sim.run(words)
                emit('%s[%d]' % (cmd, i), words, rec)
        # mutations: each kind attempted on successive commands until it
        # produces a fault; three rounds cover the full kind set
        for mk in mut_kinds * 3:
            produced = False
            for _tries in range(len(order) * 2):
                cmd = order[mi % len(order)]
                mi += 1
                ty = supported[cmd]
                a = gen.gen_command(cmd)
                words = enc.command(ty, a)
                save_choice = rng.choice
                rng.choice = lambda seq, _k=mk: _k
                mw, mkk = mutate_words(model, asm, sim, cmd, words, rng)
                rng.choice = save_choice
                if mw is None:
                    continue
                rec = sim.run(mw)
                if rec['fault'] == 0:
                    continue
                emit('MUT %s %s' % (cmd, mkk), mw, rec)
                produced = True
                break
            if not produced:
                print('warning: no %s mutation produced a fault' % mk)
        # sentinel: FFFFFFFF base/len marks the end of the record stream
        exp_lines.append('// end')
        exp_lines += ['FFFFFFFF', 'FFFFFFFF']
        (VEC_DIR / (name + '.hex')).write_text(
            '\n'.join(hex_lines) + '\n', encoding='utf-8')
        (VEC_DIR / (name + '.exp')).write_text(
            '\n'.join(exp_lines) + '\n', encoding='utf-8')
        print('wrote %s vectors to %s' % (name, VEC_DIR))
        return 0

    if args.reply_vectors:
        name, seed = args.reply_vectors
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        MAX_EXP = 384
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        hex_lines = []
        exp_lines = []
        base = 0

        def emit(tag, words, result, exec_w, rep, rep_len, fault):
            nonlocal base, hex_lines, exp_lines
            hex_lines.append('// %s' % tag)
            hex_lines += ['%08X' % w for w in words]
            rep_base = base + len(words)
            hex_lines += ['%08X' % w for w in rep]
            exp_lines.append('// %s' % tag)
            ewn = model.exec_words_count()
            ew = list(exec_w[:ewn]) + [0] * (ewn - len(exec_w))
            rw = list(rep[:MAX_EXP]) + [0] * (MAX_EXP - len(rep))
            exp_lines += ['%08X' % base, '%08X' % len(words),
                          '%08X' % result, '%08X' % len(exec_w)]
            exp_lines += ['%08X' % w for w in ew]
            exp_lines += ['%08X' % rep_base, '%08X' % rep_len,
                          '%08X' % len(rep)]
            exp_lines += ['%08X' % w for w in rw]
            exp_lines.append('%08X' % fault)
            base += len(words) + len(rep)

        ninst = 0
        for cmd in model.cmd_progs:
            info = model.cmd_info[cmd]
            if not info['reply_id']:
                continue
            ty = supported[cmd]
            for i in range(8):
                a = gen.gen_command(cmd)
                a['_flags'] = 1    # VK_COMMAND_GENERATE_REPLY_BIT_EXT
                if i == 1:
                    # force the first out pointer NULL for RPTR-absent
                    # coverage
                    ov = next((v.name for v in ty.variables
                               if 'var_out' in v.attrs
                               and (v.attrs.get('optional')
                                    or ['false'])[0] == 'true'), None)
                    if ov:
                        a[ov] = None
                if cmd == 'vkGetQueryPoolResults':
                    a['dataSize'] = rng.randint(0, 16)
                    a['pData'] = rng.randbytes(a['dataSize'])
                words = enc.command(ty, a)
                rec = sim.run(words)
                result = rng.getrandbits(32)
                try:
                    exec_w, rep = gen_reply_exec(
                        model, asm, rep_sim, cmd, ty, words, rec,
                        result, rng)
                except FaultErr as e:
                    print('reply fault %s[%d]: %s chain=%r'
                          % (cmd, i, e, rec['chain']))
                    raise
                emit('%s[%d]' % (cmd, i), words, result, exec_w, rep,
                     len(rep), 0)
                ninst += 1
        # overrun fault case: reply window one word short
        cmd = 'vkGetPhysicalDeviceProperties2'
        ty = supported[cmd]
        a = gen.gen_command(cmd)
        a['_flags'] = 1
        words = enc.command(ty, a)
        rec = sim.run(words)
        result = rng.getrandbits(32)
        exec_w, rep = gen_reply_exec(
            model, asm, rep_sim, cmd, ty, words, rec, result, rng)
        emit('OVERRUN %s' % cmd, words, result, exec_w, rep,
             len(rep) - 1, 1)
        ninst += 1
        # GENERATE_REPLY-clear case: a command with no reply program
        cmd = 'vkDestroyInstance'
        ty = supported[cmd]
        a = gen.gen_command(cmd)
        words = enc.command(ty, a)
        rec = sim.run(words)
        emit('NOREPLY %s' % cmd, words, 0, [], [], 8, 0)
        ninst += 1
        exp_lines.append('// end')
        exp_lines += ['FFFFFFFF', 'FFFFFFFF']
        (VEC_DIR / (name + '.hex')).write_text(
            '\n'.join(hex_lines) + '\n', encoding='utf-8')
        (VEC_DIR / (name + '.exp')).write_text(
            '\n'.join(exp_lines) + '\n', encoding='utf-8')
        print('wrote %s reply vectors to %s (%d instances)'
              % (name, VEC_DIR, ninst))
        return 0

    if args.session:
        name, seed = args.session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen, rng)
        insts = write_session(name, cmds, fm)
        nreset = sum(1 for c in cmds if c['reset'])
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s session to %s: %d commands, %d sub-sessions, '
              '%d replying, %d non-OK'
              % (name, VEC_DIR, len(cmds), nreset + 1, len(insts), nerr))
        return 0

    if args.payfull_session:
        name, seed = args.payfull_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen,
                                 rng, pay_words=args.paywords,
                                 kind='payfull')
        insts = write_session(name, cmds, fm)
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s payfull session to %s: %d commands, '
              '%d non-OK (paywords=%d)'
              % (name, VEC_DIR, len(cmds), nerr, args.paywords))
        return 0

    if args.bindfull_session:
        name, seed = args.bindfull_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen,
                                 rng, kind='bindfull')
        insts = write_session(name, cmds, fm)
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s bindfull session to %s: %d commands, '
              '%d non-OK' % (name, VEC_DIR, len(cmds), nerr))
        return 0

    if args.cbfull_session:
        name, seed = args.cbfull_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen,
                                 rng, kind='cbfull')
        insts = write_session(name, cmds, fm)
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s cbfull session to %s: %d commands, '
              '%d non-OK' % (name, VEC_DIR, len(cmds), nerr))
        return 0

    if args.qry_session:
        name, seed = args.qry_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen,
                                 rng, kind='qry')
        insts = write_session(name, cmds, fm)
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s qry session to %s: %d commands, '
              '%d non-OK' % (name, VEC_DIR, len(cmds), nerr))
        return 0

    if args.qry2_session:
        name, seed = args.qry2_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen,
                                 rng, kind='qry2')
        insts = write_session(name, cmds, fm)
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s qry2 session to %s: %d commands, '
              '%d non-OK' % (name, VEC_DIR, len(cmds), nerr))
        return 0

    if args.bvw_session:
        name, seed = args.bvw_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen,
                                 rng, kind='bvw')
        insts = write_session(name, cmds, fm)
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s bvw session to %s: %d commands, '
              '%d non-OK' % (name, VEC_DIR, len(cmds), nerr))
        return 0

    if args.varcount_session:
        name, seed = args.varcount_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        VEC_DIR.mkdir(parents=True, exist_ok=True)
        cmds, fm = build_session(model, asm, sim, rep_sim, enc, gen,
                                 rng, kind='varcount')
        insts = write_session(name, cmds, fm)
        nerr = sum(1 for c in cmds if c['out']['result'] != VK_OK)
        print('wrote %s varcount session to %s: %d commands, '
              '%d non-OK' % (name, VEC_DIR, len(cmds), nerr))
        return 0

    if args.transport:
        name, seed = args.transport
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        tape, exp, doc = build_transport(model, asm, sim, rep_sim, enc,
                                         gen, rng)
        write_transport(name, tape, exp, doc)
        return 0

    if args.probe_sessions:
        tname, cname, shvec = args.probe_sessions
        carry = {}
        rng = random.Random(1)
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        tape, exp, doc = build_transport(model, asm, sim, rep_sim, enc,
                                         gen, rng, carry=carry)
        write_transport(tname, tape, exp, doc)
        # fresh RNG for the compute session: identical command stream
        # to the standalone --compute-session tape; only the record
        # {gen,slot} expectations differ (carry holds ObjTab gens)
        vec = load_shvec(shvec)
        rng2 = random.Random(1)
        tape, exp, doc = build_transport(model, asm, sim, rep_sim, enc,
                                         ArgGen(model, rng2), rng2,
                                         vec=vec, carry=carry)
        write_transport(cname, tape, exp, doc)
        return 0

    if args.compute_session:
        name, shvec = args.compute_session
        rng = random.Random(1)
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        vec = load_shvec(shvec)
        tape, exp, doc = build_transport(model, asm, sim, rep_sim, enc,
                                         gen, rng, vec=vec,
                                         variant=args.variant,
                                         obj_slots=args.objslots)
        write_transport(name, tape, exp, doc)
        return 0

    if args.graphics_session:
        name, seed = args.graphics_session
        rng = random.Random(int(seed))
        gen = ArgGen(model, rng)
        rep_sim = ReplySim(model, asm)
        tape, exp, doc = build_transport(model, asm, sim, rep_sim, enc,
                                         gen, rng, gfx=name)
        write_transport(name, tape, exp, doc)
        return 0

    ap.print_help()
    return 0


if __name__ == '__main__':
    sys.exit(main())
