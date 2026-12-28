#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""gen_vn_tables.py — generate the VnDec micro-program package.

Reads the pinned venus-protocol registry (specs/venus-protocol: vk.xml +
VK_EXT_command_serialization.xml + VK_MESA_venus_protocol.xml), the checked-in
command set (vn_command_set.txt) and device profile (vn_device_profile.toml),
and emits:

  corev_apu/apu/include/g6lc_apu_vn_pkg.sv   decode/reply ROMs and tables
  corev_apu/apu/tools/g6lc_apu_vn_tables.md  human-readable per-command map

Pin validation: Mesa 26.0.8 vendored headers (banner git-307d2d0b, not
public) regenerate identically from this pin except the `types_chain.h`
strict-aliasing cast of upstream 70991d4; wire format identical (log:
build-platform/workspace/build/apu-vn/pin-validate.log).

Other baseline for later (do not check out): Ubuntu 24.04 / Mesa 24.0.x
vendored headers carry banner `git-bfa3ebfb` (vk.xml 1.3.269, wire format 1);
the matching public venus-protocol commit is
bfa3ebfbb3e8c5894accc9c81c323a24f2a89b17.

Decode micro-ops follow architecture/uncore/apu-vulkan-engine.md §4.  The
`a`/`b` operand encodings chosen here:

  U32    a=imm slot | 0x7F discard        b=-
  U64    a=q slot | 0x7F discard          b=-
  HANDLE a={q[4:0], role[2:0]}            b=kind
  PTR    a=pres slot | 0x7F               b=body ops to skip when pres==0
  STYPE  a=-                              b=constidx of expected sType
  PNEXT  a=-                              b=chain-table index (word offset in
                                            APU_VN_CHAIN)
  ARRAY  a=cnt slot                       b=arrmeta index {bound};
                                            cnt==0 skips to matching ENDARR
  ENDARR a=-                              b=-
  BLOB   a=blob slot                      b=blobmeta index
                                            {elem_bytes[7:0],max_words[31:8]}
  FLAGS  a=imm slot | 0xFF                b=constidx of allow mask
  SKIPW  a=-                              b=word count
  CHECK  a=imm slot                       b=constidx of expected value
  OBJ    a=-                              b=kind this command allocs/retires
  END    a=replyprog id                   b=-
  RET    a=-                              b=-   ends a chain-body program

  KEEP   a[7] on U32/U64/HANDLE/BLOB/PTR: the word(s) the op consumes are
         also streamed on the decoder payload port (§7b).  U32 -> 1 word,
         U64/HANDLE -> 2 words (the raw id for handles), PTR -> the 0/1
         presence word, BLOB -> all data words (the decoder steps through
         them instead of skipping).  The keep-list lives in
         vn_device_profile.toml as [keep.<vkCommand>] fields = [...].

Reply ops (APU_VN_REPLY_ROM):

  RTYPE   emit u32 command type
  RRESULT emit u32 VkResult (from executor)
  RU32    a=src                           emit u32 from src; b=src index
                                            (IMM/Q/CNT/CONST/EXEC)
  RU64    a=src                           emit u64 (2 words) from src; b=idx
  RHANDLE a=q slot                        emit q[a] verbatim (u64)
  RPTR    a=pres slot                     emit u64 pres; skip b ops if pres==0
  RCONST  b={profidx[15:0],words[15:0]}   copy profile words
  RCHAIN  b=chain-table index             replay recorded pNext chain headers,
                                          then run reply bodies in reverse
  RBLOB   a=blob slot                     emit u64 recorded count + words
  REXBUF  a={idx[4:0],src[2:0]}           emit u64 count + bytes from executor
  REND    end of reply program
  RRET    end of reply chain-body program
  REXEC   a=src, b=n                    emit n words from executor
                                            staging
"""

import argparse
import json
import re
import sys
import tomllib
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
TOOLS = Path(__file__).resolve().parent
VN_DIR = REPO.parents[3] / 'specs' / 'venus-protocol'

if not (VN_DIR / 'vkxml.py').exists():
    sys.exit('specs/venus-protocol is not initialized '
             '(git submodule update --init -- specs/venus-protocol)')
sys.path.insert(0, str(VN_DIR))

import vkxml          # noqa: E402
import vn_protocol    # noqa: E402

VN_PIN = '9fa07f3cf7810df293abe0ff6a96032192f960d3'

DEC_OPS = {'U32': 1, 'U64': 2, 'HANDLE': 3, 'PTR': 4, 'STYPE': 5, 'PNEXT': 6,
           'ARRAY': 7, 'ENDARR': 8, 'BLOB': 9, 'FLAGS': 10, 'SKIPW': 11,
           'CHECK': 12, 'OBJ': 13, 'END': 14, 'RET': 15}
REP_OPS = {'RTYPE': 1, 'RRESULT': 2, 'RU32': 3, 'RU64': 4, 'RHANDLE': 5,
           'RPTR': 6, 'RCONST': 7, 'RCHAIN': 8, 'RBLOB': 9, 'REXBUF': 10,
           'REND': 11, 'RRET': 12, 'REXEC': 13}
SRC = {'IMM': 0, 'Q': 1, 'CNT': 2, 'CONST': 3, 'EXEC': 4}

# action-table (4c): class enum order is the package's apu_vn_act_e.
ACT_CLASSES = ['UNSUPPORTED', 'ALLOC', 'RETIRE', 'BIND', 'QUERY',
               'CB_BEGIN', 'CB_END', 'CB_RESET', 'RECORD', 'SUBMIT',
               'WAIT', 'POOL_RESET', 'MAP', 'NOP_OK', 'UPDATE',
               'TRANSPORT',
               # §5a G3b-iii: host event ops — vkSetEvent/vkResetEvent
               # SETSTATE the entry's bit 0, vkGetEventStatus replies
               # VK_EVENT_SET/RESET.  The 17th class widens the enum
               # (and apu_vn_act_t) to 5 bits.
               'EVENT']
ACT_F_REPLY = 0x01          # flags bit: GENERATE_REPLY
ACT_BITS = (len(ACT_CLASSES) - 1).bit_length()   # class field width
ACT_W = ACT_BITS + 6 + 3 + 3 + 8                 # apu_vn_act_t width
QSLOT_NONE = 0x7            # all-ones sentinel of a 3-bit qslot field
ROLES = {'LOOKUP': 0, 'NEW': 1, 'RETIRE': 2, 'OPTIONAL': 3}

MAX_Q, MAX_IMM, MAX_CNT, MAX_PRES, MAX_BLOB, MAX_CHAIN = 8, 16, 4, 8, 2, 8
MAX_LOOP_DEPTH = 2
DISCARD = 0xFF
# §7b generated payload capture: KEEP is a[7] of the ROM word on these
# ops, so their discard marker is 0x7F and slot/role encodings may never
# set bit 7 (asserted in emit()).
# KEEP on ARRAY stages the element-count word (the wire u64 truncated
# to 32 bits) — it is how a struct array's presence becomes visible to
# the staged-payload parse (vkCreateGraphicsPipelines' pViewports/
# pScissors may legally be absent when the state is dynamic).
KEEPABLE_OPS = ('U32', 'U64', 'HANDLE', 'BLOB', 'PTR', 'ARRAY')
DISCARD7 = 0x7F
Q_SCRATCH, PRES_SCRATCH = 7, 7

# bitmask typedefs that carry a profile flag mask
MASKED_FLAGS = ('VkBufferUsageFlags', 'VkImageUsageFlags',
                'VkDescriptorBindingFlags')


class Unfit(Exception):
    """A command cannot be expressed within the slot rules."""


class Model:
    def __init__(self, profile):
        self.profile = profile
        reg = vkxml.VkRegistry.parse(
            VN_DIR / 'xmls' / 'vk.xml',
            [VN_DIR / 'xmls' / 'VK_EXT_command_serialization.xml',
             VN_DIR / 'xmls' / 'VK_MESA_venus_protocol.xml'])
        self.gen = vn_protocol.Gen(False, reg)
        # Gen deep-copies the registry and prunes p_next to the supported
        # extension set; use its copy so type identity is consistent.
        self.reg = self.gen.reg
        self.stype_values = self.enum_ints('VkStructureType')
        self.api_consts = self._api_consts()

        self.consts = []          # u32 pool
        self.const_idx = {}
        self.arr_meta = []
        self.blob_meta = []
        self.chain_list = []      # flat tables, see emit_chain_table()
        self.chain_tabs = {}      # key -> word offset in APU_VN_CHAIN
        self.progs = {}           # ('body',name,partial) -> op list
        self.cmd_progs = {}       # cmd name -> op list
        self.reply_progs = {}     # key -> reply op list
        self.reply_ids = {}       # cmd name -> replyprog id
        self.kind_names = ['NONE']
        self.kind_of = {}
        self.cmd_info = {}
        self.profile_words_pool = []
        self.profile_words_idx = {}
        self.profile_lane_words = {}
        self.cur_transport = False
        # §7b keep-lists: profile['keep'][cmd]['fields'] is a list of
        # dotted member paths (pointer hops transparent, struct-array
        # and struct members enter the path).  Path state is reset per
        # command in build_command().
        self.keep_cfg = profile.get('keep', {})
        self.path = []
        self.keep_paths = set()
        self.keep_seen = set()
        self.keep_cur = ''
        self.keep_layout = []    # {path, op, array} per KEEP-marked op
        self.arr_stack = []      # {'path','cnt','src'} enclosing arrays
        self.arr_info = []       # per-command array metadata for docs
        # 3d-b capture lists: profile['cap'][cmd]['fields'] marks chain-
        # body members whose u32 value must persist into the op record's
        # imm[] (allocated from the PARENT scope counter so the executor
        # can read them); APU_VN_CVAL_* names them in the package.
        self.cap_cfg = profile.get('cap', {})
        self.cval_paths = set()
        # profile['optional_handles'][cmd]['fields']: dotted member
        # paths (same naming as keep fields) whose handles may legally
        # be null on the wire — e.g. VkDescriptorImageInfo.{sampler,
        # imageView} are vk.xml noautovalidity "ignored otherwise", so
        # real Mesa sends 0 for the member the descriptor type does not
        # use.  Decode role OPTIONAL skips the HANDLE_ZERO fault; the
        # front still rejects a null where the type needs one.
        self.opt_cfg = profile.get('optional_handles', {})
        self.opt_paths = set()
        self.cval_named = {}   # member path -> persistent imm slot
        self.saved_slot_cnt = None
        # sType values collected while building chain tables (dec+rep);
        # emitted as APU_VN_STYPE_* so executors can match rec['chain']
        # sTypes.  profile['named_stypes'] adds names that never reach a
        # generated table (e.g. an unserializable refused struct).
        self.named_stypes = {}

    # ---- registry helpers ---------------------------------------------------

    def enum_ints(self, name):
        ty = self.reg.type_table.get(name)
        if ty is None or ty.enums is None:
            return {}
        out = {}
        for k, v in ty.enums.values.items():
            try:
                out[k] = int(str(v), 0)
            except ValueError:
                pass
        return out

    def _api_consts(self):
        """VK_MAX_* / VK_*_SIZE style constants -> int.  vkxml skips
        <enums type="constants"> groups, so parse them here.  Extension
        <require> enums (SPEC_VERSION values, *_EXTENSION_NAME) are also
        collected."""
        import xml.etree.ElementTree as ET
        out = {}
        for xf in ('vk.xml', 'VK_EXT_command_serialization.xml',
                   'VK_MESA_venus_protocol.xml'):
            root = ET.parse(VN_DIR / 'xmls' / xf).getroot()
            for enums in root.iterfind('enums'):
                for e in enums.iterfind('enum'):
                    try:
                        k, v = vkxml.VkEnums._parse_enum(e)
                        out[k] = int(str(v), 0)
                    except (ValueError, AssertionError, KeyError):
                        pass
            for ext in root.iter('extension'):
                for e in ext.iterfind('require/enum'):
                    if 'value' not in e.attrib or 'offset' in e.attrib:
                        continue
                    try:
                        out[e.attrib['name']] = int(e.attrib['value'], 0)
                    except ValueError:
                        pass
        for ty in self.reg.type_table.values():
            if ty.category == ty.ENUM and ty.enums is not None:
                for k, v in ty.enums.values.items():
                    try:
                        out[k] = int(str(v), 0)
                    except ValueError:
                        pass
        return out

    def enum_int(self, enum_name, key):
        return self.enum_ints(enum_name)[key]

    def const_int(self, name):
        return self.api_consts[name]

    def core_le_14(self, ty):
        for feat in self.reg.features:
            if ty in feat.types:
                return feat.number in ('1.0', '1.1', '1.2', '1.3', '1.4')
        return False

    def chain_admit(self, nty):
        """pNext chain-node admission (dec + rep tables).

        Admits core <= 1.4 structs, VK_MESA_venus_protocol nodes, all-VkBool32
        feature structs at any version, profile 'chain_structs', and profile
        'zero_bodies'."""
        if not self.gen.is_serializable(nty):
            return False
        if self.core_le_14(nty) or nty.name.endswith('MESA'):
            return True
        mem = [v for v in nty.variables
               if v.name not in ('sType', 'pNext')]
        if mem and all(v.ty.base.name == 'VkBool32' for v in mem):
            return True
        if nty.name in self.profile.get('chain_structs', []):
            return True
        return nty.name in self.profile.get('zero_bodies', [])

    def const(self, val):
        val &= 0xFFFFFFFF
        if val not in self.const_idx:
            self.const_idx[val] = len(self.consts)
            self.consts.append(val)
        return self.const_idx[val]

    def arr_meta_idx(self, bound):
        bound &= 0xFFFFFF
        if bound not in self.arr_meta:
            self.arr_meta.append(bound)
        return self.arr_meta.index(bound)

    def blob_meta_idx(self, elem_bytes, max_words):
        meta = (elem_bytes & 0xFF) | ((max_words & 0xFFFFFF) << 8)
        if meta not in self.blob_meta:
            self.blob_meta.append(meta)
        return self.blob_meta.index(meta)

    def kind(self, ty_name):
        if ty_name not in self.kind_of:
            self.kind_of[ty_name] = len(self.kind_names)
            self.kind_names.append(ty_name)
        return self.kind_of[ty_name]

    def scalar_bytes(self, base):
        cat = base.category
        if cat == vkxml.VkType.HANDLE:
            return 8
        if cat == vkxml.VkType.ENUM:
            return 8 if base.enums.bitwidth == 64 else 4
        if cat == vkxml.VkType.BITMASK:
            return self.scalar_bytes(base.typedef)
        if cat == vkxml.VkType.BASETYPE:
            if base.typedef:
                return self.scalar_bytes(base.typedef)
            return 4
        if cat == vkxml.VkType.DEFAULT:
            if base.name == 'char':
                return 1
            if base.name == 'size_t':
                return 8
            return vn_protocol.Gen.PRIMITIVE_TYPES.get(base.name, 4)
        return 0

    def struct_len_targets(self, ty):
        """Members emitted fully inside a _partial encoder: len vars that
        another member's len_names points at, except when that member is a
        static array (Mesa _get_variable_validity gates on
        'wa_require_static_len' -- e.g. VkPhysicalDeviceMemoryProperties
        skips memoryTypeCount but still sends all memoryTypes[])."""
        targets = set()
        for var in ty.variables:
            if 'wa_require_static_len' in var.attrs:
                continue
            for ln in var.attrs.get('len_names', []):
                if not ln:
                    continue
                found = ty.find_variables(ln)
                if found:
                    targets.add(found[-1].name)
        return targets

    def partial_emit(self, ty, var):
        """Per-member validity of a _partial encoder, mirroring
        vn_protocol.py:_get_variable_validity for struct_is_partial:
        len targets are VALID (full emit), HANDLE/STRUCT members are
        PARTIAL (recursive partial emit), everything else is INVALID
        (skipped)."""
        if var.name in ('sType', 'pNext'):
            return 'full'
        if var.name in self.struct_len_targets(ty):
            return 'full'
        if var.ty.base.category in (vkxml.VkType.HANDLE,
                                    vkxml.VkType.STRUCT):
            return 'partial'
        return None

    def flag_mask_const(self, base):
        masks = self.profile.get('flag_masks', {})
        if base.name not in MASKED_FLAGS or base.name not in masks:
            return None
        enum_name = base.requires.name if base.requires else None
        vals = self.enum_ints(enum_name) if enum_name else {}
        if masks[base.name] == 'ALL':
            # protocol validity only — every spec-defined bit decodes;
            # semantic support is decided by the executor (e.g. the
            # IMGFMT usage check), so queries may probe any combination.
            mask = 0
            for v in vals.values():
                mask |= v
            return self.const(mask)
        try:
            return self.const(int(masks[base.name], 0))
        except ValueError:
            pass
        prefix = {'VkBufferUsageFlags': 'VK_BUFFER_USAGE_',
                  'VkImageUsageFlags': 'VK_IMAGE_USAGE_',
                  'VkDescriptorBindingFlags':
                      'VK_DESCRIPTOR_BINDING_'}[base.name]
        mask = 0
        for part in masks[base.name].split('|'):
            key = prefix + part + '_BIT'
            if key not in vals:
                raise Unfit('unknown flag %s for %s' % (key, base.name))
            mask |= vals[key]
        return self.const(mask)

    def array_bound(self, elem_base, member_name):
        b = self.profile.get('bounds', {})
        return int(b.get(elem_base.name, b.get(member_name,
                                             b.get('default', 256))))

    def blob_bound(self, member_name):
        return int(self.profile.get('blob_bounds', {}).get(
            member_name, self.profile.get('blob_bounds', {}).get(
                'default', 1048576)))

    # ---- program emission ---------------------------------------------------

    def _alloc(self, what):
        """Persistent-scope slot allocation; raises Unfit on overflow."""
        # TRANSPORT commands carry no slot data at all: the record is
        # only the validation/length carrier (type/fault/words/chain);
        # the pump re-parses argument words from the stream itself
        # (6b).  This is what lets e.g. vkCreateRingMESA (eleven u64
        # operands) fit the slot budget.
        if self.cur_transport and what in ('q', 'imm', 'pres'):
            return DISCARD if what != 'pres' else 0xFF
        m = {'q': MAX_Q, 'imm': MAX_IMM, 'pres': MAX_PRES,
             'blob': MAX_BLOB}[what]
        cur = self.slot_cnt[what]
        if cur >= m:
            raise Unfit('%s slots exhausted (>%d)' % (what, m))
        self.slot_cnt[what] = cur + 1
        return cur

    def q_slot(self, scope):
        return Q_SCRATCH if scope else self._alloc('q')

    def imm_slot(self, scope):
        return DISCARD if scope else self._alloc('imm')

    def pres_slot(self, scope):
        return PRES_SCRATCH if scope else self._alloc('pres')

    def blob_slot(self, scope):
        if scope or (self.act_class(self.cur_cmd) == 'RECORD' and
                     self.slot_cnt['blob'] >= MAX_BLOB):
            self._scratch_blob ^= 1
            return self._scratch_blob
        return self._alloc('blob')

    def cnt_slot(self, scope):
        """Lowest cnt slot not live.  Top-level array counts stay live to
        the end of the command (record); element-scoped counts are freed at
        ENDARR."""
        for i in range(MAX_CNT):
            if i not in self.cnt_live:
                self.cnt_live.add(i)
                self.cnt_stack.append((i, bool(scope)))
                return i
        raise Unfit('cnt slots exhausted (loop nesting too deep)')

    def cnt_endarr(self):
        slot, scratch = self.cnt_stack.pop()
        if scratch:
            self.cnt_live.discard(slot)

    def emit(self, op, a=0, b=0, note='', keep=0):
        if op in KEEPABLE_OPS and a == DISCARD:
            a = DISCARD7
        assert not keep or op in KEEPABLE_OPS, \
            'KEEP on non-payload op %s' % op
        assert op not in KEEPABLE_OPS or not (a & 0x80), \
            'KEEPABLE op %s uses a[7]' % op
        if keep:
            self.keep_seen.add(self.keep_cur)
            self.keep_layout.append(
                {'path': self.keep_cur, 'op': op,
                 'array': self.arr_stack[-1]['path']
                 if self.arr_stack else None})
        self.prog.append([op, a, b, note, keep])

    def emit_scalar(self, var, scope, keep=0):
        base = var.ty.base
        # 3d-b: profile-declared capture — the member's value must reach
        # the op record's persistent imm[] (chain-body scopes allocate
        # fresh scratch, so the slot comes from the parent counter).
        if self.keep_cur in self.cval_paths:
            if self.scalar_bytes(base) != 4:
                raise Unfit('cap field %s is not a u32' % self.keep_cur)
            cnt = self.saved_slot_cnt \
                if self.saved_slot_cnt is not None else self.slot_cnt
            slot = cnt['imm']
            if slot >= MAX_IMM:
                raise Unfit('cap field %s out of imm slots'
                            % self.keep_cur)
            cnt['imm'] = slot + 1
            self.cval_named[self.keep_cur] = slot
            self.emit('U32', slot, 0, var.name)
            return
        size = self.scalar_bytes(base)
        if base.category == vkxml.VkType.BITMASK and size == 4:
            mc = self.flag_mask_const(base)
            if mc is not None:
                if keep:
                    raise Unfit('keep field %s maps to non-keepable '
                                'FLAGS op' % self.keep_cur)
                self.emit('FLAGS', self.imm_slot(scope), mc, var.name)
                return
        if size in (1, 2, 4):
            if not scope and (keep or self.slot_cnt['imm'] >= MAX_IMM) and \
                    self.slot_cnt['imm'] >= MAX_IMM:
                self.emit('U32', DISCARD, 0, var.name, keep)
            else:
                self.emit('U32', self.imm_slot(scope), 0, var.name, keep)
        elif size == 8:
            # element-scope u64s discard like u32s: storing them in the
            # q7 scratch would clobber the last in-element handle there
            # (e.g. VkDescriptorBufferInfo.buffer) while leaving its
            # kind/role behind.
            if not scope and self.slot_cnt['q'] >= MAX_Q and keep:
                self.emit('U64', DISCARD, 0, var.name, keep)
            else:
                self.emit('U64', DISCARD if scope else self.q_slot(scope),
                          0, var.name, keep)
        else:
            raise Unfit('scalar %s has odd size %d' % (var.name, size))

    def obj_tail(self, cmd):
        for pre in ('vkDestroy', 'vkFree'):
            if cmd.startswith(pre):
                return cmd[len(pre):]
        return ''

    def retired_kind_name(self, cmd):
        """Handle type a Destroy/Free command retires, or None."""
        if cmd.startswith('vkDestroy'):
            return 'Vk' + cmd[len('vkDestroy'):]
        return {'vkFreeMemory': 'VkDeviceMemory',
                'vkFreeCommandBuffers': 'VkCommandBuffer',
                'vkFreeDescriptorSets': 'VkDescriptorSet'}.get(cmd)

    def emit_handle(self, var, scope, out, keep=0):
        base = var.ty.base
        role = 'LOOKUP'
        if out:
            role = 'NEW'
        elif base.name == self.retired_kind_name(self.cur_cmd):
            role = 'RETIRE'
        elif var.is_optional() or self.keep_cur in self.opt_paths:
            role = 'OPTIONAL'
        slot = self.q_slot(scope)
        # TRANSPORT commands discard q slots (the pump re-parses the raw
        # argument words itself).  A HANDLE op always stores into a q
        # slot in the decoder — there is no discard encoding for it —
        # so emit a discarded U64 instead: same two-word consumption,
        # no slot write, no HANDLE_ZERO check (the transport layer does
        # its own operand validation).
        if slot == DISCARD:
            self.emit('U64', DISCARD, 0, '%s:%s' % (var.name, role), keep)
        else:
            self.emit('HANDLE', (slot << 3) | ROLES[role],
                      self.kind(base.name), '%s:%s' % (var.name, role), keep)
            if not scope:
                self.q_info.append((slot, var.name, role))
        return slot

    def emit_member(self, parent, var, scope, partial):
        base = var.ty.base
        name = var.name
        cat = base.category
        # §7b keep path: struct-array and plain-struct members enter the
        # path; pointer hops are transparent (pCreateInfo is invisible,
        # so 'pBindings.binding' names a member of *pCreateInfo).
        self.keep_cur = '.'.join(self.path + [name])
        keep = 1 if self.keep_cur in self.keep_paths else 0

        if name == 'sType' and parent.s_type:
            self.emit('STYPE', 0,
                      self.const(self.stype_values[parent.s_type]), 'sType')
            return
        if var.is_p_next():
            self.emit('PNEXT', 0, self.chain_tbl(parent, partial), 'pNext')
            return

        if var.is_dynamic_array() or var.is_blob():
            if cat == vkxml.VkType.HANDLE and keep and name == 'pImmutableSamplers':
                # Keep the presence/count as well as each handle. A raw
                # blob loses the boundary of optional immutable arrays.
                cnt = self.cnt_slot(scope)
                self.emit('ARRAY', cnt,
                          self.arr_meta_idx(self.array_bound(base, name)),
                          name, keep)
                self.emit_handle(var, True, False, keep)
                self.emit('ENDARR')
                self.cnt_endarr()
                return
            # array of C strings: outer count + per-element blob
            if cat == vkxml.VkType.DEFAULT and base.name == 'char' and \
                    var.ty.indirection_depth() >= 2:
                cnt = self.cnt_slot(scope)
                self.emit('ARRAY', cnt,
                          self.arr_meta_idx(self.array_bound(base, name)),
                          name)
                self.emit('BLOB', self.blob_slot(True),
                          self.blob_meta_idx(1,
                                             (self.blob_bound(name) + 3) // 4),
                          name + '[]', keep)
                self.emit('ENDARR')
                self.cnt_endarr()
                return
            # out blob (vkGetQueryPoolResults::pData): the wire carries
            # only the u64 byte count, no payload (Mesa
            # vn_encode_vkGetQueryPoolResults).  elem_bytes=0 records the
            # count position without consuming words.
            if var.is_blob() and 'var_out' in var.attrs:
                slot = self.blob_slot(scope)
                self.emit('BLOB', slot,
                          self.blob_meta_idx(
                              0, (self.blob_bound(name) + 3) // 4),
                          name, keep)
                if not scope:
                    self.blob_map[name] = slot
                return
            # masked bitmask array: ARRAY + per-element FLAGS(mask) +
            # ENDARR — decode validates each element word against the
            # profile mask (VkDescriptorSetLayoutBindingFlagsCreateInfo.
            # pBindingFlags at mask 0: every flag bit requires a
            # descriptor-indexing feature the device does not advertise).
            # A keep-listed masked array instead falls through to the
            # blob path so its raw words stream to pay (DI-H2 needs the
            # per-binding flags; the consumer validates them).
            if cat == base.BITMASK:
                fmc = self.flag_mask_const(base)
                if fmc is not None and not keep:
                    cnt = self.cnt_slot(scope)
                    self.emit('ARRAY', cnt,
                              self.arr_meta_idx(
                                  self.array_bound(base, name)), name)
                    self.emit('FLAGS', DISCARD, fmc, name + '[]')
                    self.emit('ENDARR')
                    self.cnt_endarr()
                    return
            # scalar/blob array: raw recording
            if var.is_blob() or var.has_c_string() or cat in (
                    base.DEFAULT, base.BASETYPE, base.ENUM, base.BITMASK,
                    base.HANDLE) or cat == vkxml.VkType.FUNCPOINTER:
                eb = 1 if (var.is_blob() or base.name in ('char', 'void')) \
                    else self.scalar_bytes(base)
                slot = self.blob_slot(scope)
                self.emit('BLOB', slot,
                          self.blob_meta_idx(eb,
                                             (self.blob_bound(name) + 3) // 4),
                          name, keep)
                if not scope:
                    self.blob_map[name] = slot
                return
            # struct/union array.  Past MAX_LOOP_DEPTH, fixed-size elements
            # are recorded verbatim as a blob instead of being walked.
            if self.depth >= MAX_LOOP_DEPTH:
                n = self.struct_words(base)
                if n is None:
                    raise Unfit('loop depth > %d and element %s is not '
                                'fixed-size' % (MAX_LOOP_DEPTH, base.name))
                slot = self.blob_slot(scope)
                self.emit('BLOB', slot,
                          self.blob_meta_idx(
                              n * 4, (self.blob_bound(name) + 3) // 4),
                          name)
                if not scope:
                    self.blob_map[name] = slot
                return
            cnt = self.cnt_slot(scope)
            # §7b keep on a struct array stages the element-count word;
            # the element fields keep on their own member paths.
            self.emit('ARRAY', cnt,
                      self.arr_meta_idx(self.array_bound(base, name)), name,
                      keep)
            if not scope:
                self.persist_cnt.append((cnt, name))
            self.arr_info.append(
                {'path': self.keep_cur, 'cnt': cnt,
                 'src': var.attrs.get('len_exprs', [name + ' count'])[0]})
            self.path.append(name)
            self.arr_stack.append(self.arr_info[-1])
            self.depth += 1
            elem_partial = 'var_out' in var.attrs or partial
            self.emit_struct(base, True, elem_partial)
            self.depth -= 1
            self.arr_stack.pop()
            self.path.pop()
            self.emit('ENDARR')
            self.cnt_endarr()
            return

        if var.ty.is_static_array():
            dim_s = var.ty.static_array_size()
            try:
                dim = int(str(dim_s), 0)
            except ValueError:
                dim = self.const_int(dim_s)
            # every static array is preceded by vn_encode_array_size(dim)
            # on the wire; scalar payloads are recorded as a blob
            if cat not in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                eb = self.scalar_bytes(base)
                slot = self.blob_slot(scope)
                self.emit('BLOB', slot,
                          self.blob_meta_idx(eb, (dim * eb + 3) // 4),
                          name, keep)
                if not scope:
                    self.blob_map[name] = slot
                return
            if self.depth >= MAX_LOOP_DEPTH:
                n = self.struct_words(base)
                if n is None:
                    raise Unfit('loop depth > %d and static element %s is '
                                'not fixed-size' % (MAX_LOOP_DEPTH,
                                                    base.name))
                slot = self.blob_slot(scope)
                self.emit('BLOB', slot,
                          self.blob_meta_idx(n * 4, (dim * n + 3) // 4),
                          name, keep)
                if not scope:
                    self.blob_map[name] = slot
                return
            if keep:
                raise Unfit('keep field %s names a struct array; keep '
                            'its element fields' % self.keep_cur)
            cnt = self.cnt_slot(scope)
            self.emit('ARRAY', cnt, self.arr_meta_idx(dim), name)
            if not scope:
                self.persist_cnt.append((cnt, name))
            self.arr_info.append(
                {'path': self.keep_cur, 'cnt': cnt,
                 'src': '%d elements' % dim})
            self.path.append(name)
            self.arr_stack.append(self.arr_info[-1])
            self.depth += 1
            self.emit_struct(base, True, partial)
            self.depth -= 1
            self.arr_stack.pop()
            self.path.pop()
            self.emit('ENDARR')
            self.cnt_endarr()
            return

        if var.ty.is_pointer():
            pres = self.pres_slot(scope)
            if not scope:
                self.pres_map[name] = pres
            if not self.gen.is_serializable(base):
                self.emit('PTR', pres, 0, name, keep)   # presence only
                return
            mark = len(self.prog)
            self.emit('PTR', pres, 0, name, keep)
            # vn_protocol.py validity model: non-const pointers are 'var_out';
            # a var_out that also appears in another var's len_names is
            # in/out ('var_in' names the array it counts).  Mesa encodes
            # the pointee for in and in/out params (pPhysicalDeviceCount in
            # vkEnumeratePhysicalDevices sends presence + u32 value); a
            # pure-out scalar sends presence only (pApiVersion in
            # vkEnumerateInstanceVersion).  Out handles still send their
            # current id; out structs are partial-encoded.
            out = 'var_out' in var.attrs
            inout = out and 'var_in' in var.attrs
            if cat == vkxml.VkType.HANDLE:
                slot = self.emit_handle(var, scope, out)
                if out and not scope:
                    self.q_map[name] = slot
            elif cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                self.emit_struct(base, scope, partial or (out and not inout))
            elif inout or not out:
                self.emit_scalar(var, scope)
            # else: pure-out scalar/blob -> presence word only
            self.prog[mark][2] = len(self.prog) - mark - 1
            return

        # plain member
        if cat == vkxml.VkType.HANDLE:
            self.emit_handle(var, scope, 'var_out' in var.attrs, keep)
            return
        if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
            if keep:
                raise Unfit('keep field %s names a struct; keep its '
                            'members' % self.keep_cur)
            self.path.append(name)
            self.emit_struct(base, scope, partial)
            self.path.pop()
            return
        # feature-request bools: validated against the profile allow-mask
        # and discarded rather than consuming an imm slot
        if base.name == 'VkBool32' and parent.name.endswith(
                ('Features', 'FeaturesKHR', 'FeaturesEXT')):
            if keep:
                raise Unfit('keep field %s maps to non-keepable FLAGS op'
                            % self.keep_cur)
            allowed = 1 if self.profile.get('features', {}).get(
                name, False) else 0
            self.emit('FLAGS', DISCARD, self.const(allowed), name)
            return
        self.emit_scalar(var, scope, keep)

    def emit_struct(self, ty, scope, partial):
        if ty.category == ty.UNION:
            tag = vn_protocol.Gen.UNION_DEFAULT_TAGS.get(ty.name)
            if tag is None:
                raise Unfit('union %s has no default tag' % ty.name)
            # Mesa emits a u32 default-tag word before the union member
            # (vn_encode_VkClearColorValue: `static const uint32_t tag`)
            self.emit('CHECK', DISCARD, self.const(tag),
                      '%s tag %d' % (ty.name, tag))
            var = ty.variables[tag]
            self.emit_member(ty, var, scope, partial)
            return
        for var in ty.variables:
            if partial:
                mode = self.partial_emit(ty, var)
                if mode is None:
                    continue
                # sType/pNext keep the parent's partial context (the
                # chain table variant is keyed on it); 'full' members
                # emit fully, 'partial' members recursively
                self.emit_member(
                    ty, var, scope,
                    partial if var.name in ('sType', 'pNext')
                    else mode == 'partial')
                continue
            self.emit_member(ty, var, scope, partial)

    # ---- chain tables and body programs -------------------------------------

    def chain_tbl(self, parent, partial):
        key = ('dec', parent.name, bool(partial))
        if key in self.chain_tabs:
            return self.chain_tabs[key]
        tbl = len(self.chain_list)
        self.chain_tabs[key] = tbl
        entries = []           # (stype, ('body',name,partial))
        self.chain_list.append({'key': key, 'entries': entries})
        for nty in parent.p_next:
            # core <= 1.1 candidates plus VK_MESA_venus_protocol chain
            # nodes (VkRingMonitorInfoMESA/VkRingPriorityInfoMESA on
            # VkRingCreateInfoMESA, VkImportMemoryResourceInfoMESA on
            # VkMemoryAllocateInfo, ...), every all-VkBool32 feature
            # struct, and the profile's zero_bodies allowlist — see
            # chain_admit() for the honesty argument.
            if not self.chain_admit(nty):
                continue
            st = self.stype_values.get(nty.s_type)
            if st is None:
                continue
            self.named_stypes[nty.name] = st
            pkey = ('body', nty.name, bool(partial))
            if pkey not in self.progs:
                self.progs[pkey] = None
                self.progs[pkey] = self.build_body_prog(nty, partial)
            entries.append((st, pkey))
        return tbl

    def build_body_prog(self, ty, partial):
        """Chain-node program: PNEXT continuation + members + RET."""
        saved = (self.prog, self.slot_cnt, self.depth,
                 self._scratch_blob, self.cnt_live, self.cnt_stack,
                 self.path, self.arr_stack, self.keep_cur,
                 self.saved_slot_cnt)
        self.prog = []
        self.slot_cnt = {'q': 0, 'imm': 0, 'pres': 0, 'blob': 0}
        self.depth = 1          # scratch scope semantics
        self._scratch_blob = 0
        self.cnt_live = set(self.cnt_live)   # outer counts stay live
        self.cnt_stack = []
        # chain-node member paths are prefixed by the node type so a
        # command keep-list can never reach inside a chain body
        self.path = [ty.name]
        self.arr_stack = []
        # chain-body captures allocate persistent imm slots from the
        # parent scope's counter (saved above)
        self.saved_slot_cnt = saved[1]
        # no PNEXT op here: a chain node's own pNext is the chain
        # continuation consumed by the parent's PNEXT op, not part of
        # the body (Mesa _pnext: pres,stype pairs forward, then bodies
        # in reverse order)
        for var in ty.variables:
            if var.name in ('sType', 'pNext'):
                continue
            if partial:
                mode = self.partial_emit(ty, var)
                if mode is None:
                    continue
                self.emit_member(ty, var, True, mode == 'partial')
                continue
            self.emit_member(ty, var, True, partial)
        self.emit('RET')
        prog = self.prog
        (self.prog, self.slot_cnt, self.depth,
         self._scratch_blob, self.cnt_live, self.cnt_stack,
         self.path, self.arr_stack, self.keep_cur,
         self.saved_slot_cnt) = saved
        return prog

    # ---- command program ----------------------------------------------------

    def build_command(self, name):
        ty = next(t for t in
                  self.gen.supported_types[vkxml.VkType.COMMAND]
                  if t.name == name)
        self.cur_cmd = name
        self.cur_transport = self.act_class(name) == 'TRANSPORT'
        self.prog = []
        self.slot_cnt = {'q': 0, 'imm': 0, 'pres': 0, 'blob': 0}
        self.depth = 0
        self._scratch_blob = 0
        self.cnt_live = set()
        self.cnt_stack = []
        self.persist_cnt = []
        self.pres_map = {}
        self.q_map = {}
        self.blob_map = {}
        self.q_info = []      # (slot, var name, role) at top scope
        self.path = []
        self.saved_slot_cnt = None
        self.keep_paths = set(self.keep_cfg.get(name, {}).get(
            'fields', []))
        self.cval_paths = set(self.cap_cfg.get(name, {}).get(
            'fields', []))
        self.opt_paths = set(self.opt_cfg.get(name, {}).get(
            'fields', []))
        self.keep_seen = set()
        self.keep_layout = []
        self.arr_stack = []
        self.arr_info = []
        for var in ty.variables:
            self.emit_member(ty, var, False, False)
        missing = self.keep_paths - self.keep_seen
        if missing:
            raise Unfit('%s: keep fields not emitted: %s'
                        % (name, ', '.join(sorted(missing))))
        # OBJ: the object kind this command allocates/retires, if any
        obj_kind = None
        tail = self.retired_kind_name(name)
        for var in ty.variables:
            b = var.ty.base
            if b.category != vkxml.VkType.HANDLE:
                continue
            if 'var_out' in var.attrs:
                obj_kind = self.kind(b.name)
            elif tail and b.name == tail:
                obj_kind = self.kind(b.name)
        if obj_kind is not None:
            self.emit('OBJ', 0, obj_kind, '')
        reply_id = self.build_reply(ty)
        self.emit('END', reply_id, 0, '')
        self.cmd_progs[name] = self.prog
        self.cmd_info[name] = {
            'type_name': ty.attrs.get('c_type'),
            'type_id': self.enum_int('VkCommandTypeEXT',
                                     ty.attrs['c_type']),
            'prog': self.prog,
            'reply_id': reply_id,
            'obj_kind': obj_kind or 0,
            'q_info': list(self.q_info),
            'blob_map': dict(self.blob_map),
            'act': self.act_record(name, obj_kind or 0, reply_id),
            'slots': {k: self.slot_cnt[k] for k in self.slot_cnt},
            'cnt': [n for _, n in []],
            'keep_layout': self.keep_layout,
            'arr_info': self.arr_info,
        }
        return self.prog

    # ---- action classification (design doc 4c) ------------------------------

    def act_class(self, name):
        """Class name per the apu-vulkan-engine 4c table; name rules only."""
        # transport (6b): the pump executes these itself, not vnfront;
        # checked before the vkCreate/vkDestroy prefixes catch the ring
        # commands.  vkGetMemoryResourcePropertiesMESA is a real QUERY.
        if name == 'vkGetMemoryResourcePropertiesMESA':
            return 'QUERY'
        if name in ('vkSetReplyCommandStreamMESA',
                    'vkSeekReplyCommandStreamMESA',
                    'vkExecuteCommandStreamsMESA',
                    'vkCreateRingMESA', 'vkDestroyRingMESA',
                    'vkNotifyRingMESA', 'vkWriteRingExtraMESA',
                    'vkSubmitVirtqueueSeqnoMESA',
                    'vkWaitVirtqueueSeqnoMESA', 'vkWaitRingSeqnoMESA',
                    'vkImportSemaphoreResourceMESA',
                    'vkWaitSemaphoreResourceMESA'):
            return 'TRANSPORT'
        if name.startswith('vkCmd'):
            return 'RECORD'
        if name == 'vkBeginCommandBuffer':
            return 'CB_BEGIN'
        if name == 'vkEndCommandBuffer':
            return 'CB_END'
        if name == 'vkResetCommandBuffer':
            return 'CB_RESET'
        if name in ('vkQueueSubmit', 'vkQueueSubmit2'):
            return 'SUBMIT'
        if name in ('vkQueueWaitIdle', 'vkDeviceWaitIdle',
                    'vkWaitForFences', 'vkGetFenceStatus',
                    'vkResetFences', 'vkWaitSemaphores'):
            return 'WAIT'
        if name in ('vkResetCommandPool', 'vkResetDescriptorPool'):
            return 'POOL_RESET'
        if name in ('vkMapMemory', 'vkUnmapMemory', 'vkUnmapMemory2',
                    'vkFlushMappedMemoryRanges',
                    'vkInvalidateMappedMemoryRanges'):
            return 'MAP'
        if name in ('vkCreatePipelineCache', 'vkDestroyPipelineCache',
                    'vkMergePipelineCaches', 'vkTrimCommandPool',
                    'vkTransitionImageLayout'):
            return 'NOP_OK'
        if name == 'vkUpdateDescriptorSets':
            return 'UPDATE'
        if name.startswith('vkBindBufferMemory') or \
                name.startswith('vkBindImageMemory'):
            return 'BIND'
        if name.startswith('vkDestroy') or name.startswith('vkFree'):
            return 'RETIRE'
        if name.startswith('vkGetPhysicalDevice') or \
                name.startswith('vkEnumerate') or \
                'Requirements' in name or \
                name in ('vkGetDeviceMemoryCommitment',
                         'vkGetRenderAreaGranularity',
                         'vkGetRenderingAreaGranularity',
                         'vkGetImageSubresourceLayout',
                         'vkGetImageSubresourceLayout2',
                         'vkGetDeviceImageSubresourceLayout',
                         'vkGetQueryPoolResults',
                         'vkGetSemaphoreCounterValue',
                         'vkGetBufferDeviceAddress',
                         'vkGetBufferOpaqueCaptureAddress',
                         'vkGetDeviceMemoryOpaqueCaptureAddress',
                         'vkGetDeviceGroupPeerMemoryFeatures',
                         'vkGetDescriptorSetLayoutSupport',
                         'vkGetPrivateData',
                         'vkGetPipelineCacheData'):
            return 'QUERY'
        if name in ('vkGetEventStatus', 'vkSetEvent', 'vkResetEvent',
                    'vkResetQueryPool', 'vkSignalSemaphore',
                    'vkSetPrivateData', 'vkCopyImageToImage'):
            return 'EVENT'
        if name.startswith('vkCreate') or name.startswith('vkAllocate') \
                or name.startswith('vkGetDeviceQueue'):
            return 'ALLOC'
        return 'UNSUPPORTED'

    def act_record(self, name, obj_kind, reply_id):
        """{class, obj_kind, parent_qslot, cmdbuf_qslot, flags} word."""
        cls = self.act_class(name)
        parent_q = next((s for s, _n, r in self.q_info if r == 'LOOKUP'),
                        QSLOT_NONE)
        cb_q = next((s for s, n, _r in self.q_info
                     if n == 'commandBuffer'), QSLOT_NONE)
        flags = ACT_F_REPLY if reply_id else 0
        # flags[1]: encoded blob slot that carries the out ids for a
        # blob-allocating command (AllocateDescriptorSets puts the out
        # array in blob 1; AllocateCommandBuffers / Create*Pipelines in
        # blob 0).  Derived from the reply program's first RBLOB.
        blob_sel = next((op[1] & 1 for op in
                         self.reply_progs.get(('reply', name), [])
                         if op[0] == 'RBLOB'), 0)
        flags |= blob_sel << 1
        return {'class': cls, 'obj_kind': obj_kind, 'parent_q': parent_q,
                'cb_q': cb_q, 'flags': flags}

    # ---- reply --------------------------------------------------------------

    def build_reply(self, ty):
        if not ty.ret and not any('var_out' in v.attrs
                                  for v in ty.variables):
            return 0
        ops = [['RTYPE', 0, 0, ty.name]]
        if ty.ret:
            ops.append(['RRESULT', 0, 0, ''])
        for var in ty.variables:
            if 'var_out' not in var.attrs:
                continue
            ops.extend(self.reply_var(var))
        ops.append(['REND', 0, 0, ''])
        key = ('reply', ty.name)
        self.reply_progs[key] = ops
        rid = len([k for k in self.reply_ids.values() if k]) + 1
        self.reply_ids[ty.name] = rid
        return rid

    def reply_var(self, var):
        base = var.ty.base
        cat = base.category
        ops = []
        if var.is_dynamic_array() or var.is_blob():
            if cat == vkxml.VkType.HANDLE:
                ops.append(['RBLOB', self.blob_map.get(var.name, 0), 0,
                            var.name])
            else:
                # b = payload bytes per element (1 for raw blobs); the
                # reply emits u64 element/byte count then
                # ceil(count*eb/4) words from the executor buffer
                if var.is_blob():
                    eb = 1
                elif cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                    sw = self.struct_words(base) or 0
                    # chainable elements carry an sType word and a NULL
                    # pNext u64 in the reply stream
                    # (vn_decode_<elem> per element); non-empty element
                    # chains are not representable by REXBUF
                    if base.s_type:
                        sw += 3
                    eb = 4 * sw
                else:
                    eb = self.scalar_bytes(base)
                ops.append(['REXBUF', SRC['EXEC'], eb, var.name])
            return ops
        if var.ty.is_pointer():
            pres = self.pres_map.get(var.name, 0)
            ops.append(['RPTR', pres, 0, var.name])
            mark = len(ops) - 1
            if cat == vkxml.VkType.HANDLE:
                ops.append(['RHANDLE', self.q_map.get(var.name, 0), 0,
                            var.name])
            elif cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                if base.s_type:
                    ops.append(['RU32', SRC['CONST'],
                                self.const(self.stype_values[base.s_type]),
                                'sType'])
                if any(v.is_p_next() for v in base.variables):
                    ops.append(['RCHAIN', 0, self.rchain_tbl(base),
                                var.name])
                ops.extend(self.reply_body(base))
            else:
                size = self.scalar_bytes(base)
                ops.append(['RU64' if size == 8 else 'RU32',
                            SRC['EXEC'], 0, var.name])
            ops[mark][2] = len(ops) - mark - 1
            return ops
        size = self.scalar_bytes(base)
        ops.append(['RU64' if size == 8 else 'RU32', SRC['EXEC'], 0,
                    var.name])
        return ops

    def reply_body(self, ty):
        """Body of a reply out-struct: RCONST profile block or REXEC."""
        body_ty = ty
        words = self.profile_words(ty)
        if words is None:
            # *2 wrappers ({sType,pNext,single member}) around a
            # profile struct reuse the member's profile block
            mem = [v for v in ty.variables
                   if v.name not in ('sType', 'pNext')]
            if len(mem) == 1 and mem[0].ty.base.category in (
                    vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                body_ty = mem[0].ty.base
                words = self.profile_words(body_ty)
        if words is not None:
            idx = self.profile_block(words, body_ty)
            return [['RCONST', 0, (idx | (len(words) << 16)), ty.name]]
        n = self.struct_words(ty)
        if n is None:
            n = 0
        return [['REXEC', SRC['EXEC'], n, ty.name]]

    def rchain_tbl(self, ty):
        key = ('rep', ty.name)
        if key in self.chain_tabs:
            return self.chain_tabs[key]
        tbl = len(self.chain_list)
        self.chain_tabs[key] = tbl
        entries = []
        self.chain_list.append({'key': key, 'entries': entries})
        for nty in ty.p_next:
            if not self.chain_admit(nty):
                continue
            st = self.stype_values.get(nty.s_type)
            if st is None:
                continue
            self.named_stypes[nty.name] = st
            # reply chain bodies are keyed by (node, parent): Mesa's
            # *_pnext walks the whole chain against the PARENT's
            # candidate set, so a node's continuation must look the next
            # recorded node up in this table (`tbl`), not a per-node one.
            # RCHAIN is emitted unconditionally so the last body emits
            # the u64(0) chain terminator.
            pkey = ('rbody', nty.name, ty.name)
            if pkey not in self.reply_progs:
                ops = [['RCHAIN', 0, tbl, nty.name]]
                ops.extend(self.reply_body(nty))
                ops.append(['RRET', 0, 0, ''])
                self.reply_progs[pkey] = ops
            entries.append((st, pkey))
        return tbl

    # ---- static word counting / profile blocks -------------------------------

    def struct_words(self, ty, depth=0):
        if ty.category == ty.UNION:
            tag = vn_protocol.Gen.UNION_DEFAULT_TAGS.get(ty.name)
            if tag is None:
                return None
            n = self.member_words(ty, ty.variables[tag], depth + 1)
            return None if n is None else n + 1
        if depth > 6:
            return None
        words = 0
        for var in ty.variables:
            if var.name in ('sType', 'pNext'):
                continue
            n = self.member_words(ty, var, depth + 1)
            if n is None:
                return None
            words += n
        return words

    def member_words(self, parent, var, depth):
        base = var.ty.base
        cat = base.category
        if var.is_dynamic_array() or var.is_blob() or var.ty.is_pointer():
            return None
        if var.ty.is_static_array():
            dim_s = var.ty.static_array_size()
            try:
                dim = int(str(dim_s), 0)
            except ValueError:
                dim = self.const_int(dim_s)
            # every static member array carries a u64 array_size(dim)
            # marker before its elements on the wire (Mesa emits
            # vn_encode_array_size(dim) in both directions)
            if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                n = self.struct_words(base, depth)
                return None if n is None else 2 + n * dim
            sz = self.scalar_bytes(base)
            return 2 + (dim * sz + 3) // 4
        if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
            return self.struct_words(base, depth)
        sz = self.scalar_bytes(base)
        return (sz + 3) // 4 if sz else 1

    def zero_member_words(self, var, out):
        """Append one member's all-zero body, preserving the u64
        array_size(dim) marker a static array carries on the wire and
        any union default tag (mirrors member_skeleton in
        vn_golden.py)."""
        base = var.ty.base
        cat = base.category
        if var.ty.is_static_array():
            dim_s = var.ty.static_array_size()
            try:
                dim = int(str(dim_s), 0)
            except ValueError:
                dim = self.const_int(dim_s)
            out += [dim, 0]
            if cat in (vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                for _ in range(dim):
                    self.zero_struct_words(base, out)
            else:
                out += [0] * ((dim * self.scalar_bytes(base) + 3) // 4)
            return
        if cat == vkxml.VkType.UNION:
            tag = vn_protocol.Gen.UNION_DEFAULT_TAGS.get(base.name)
            if tag is None:
                out += [0] * (self.struct_words(base) or 0)
                return
            out.append(tag)
            self.zero_member_words(base.variables[tag], out)
            return
        if cat == vkxml.VkType.STRUCT:
            self.zero_struct_words(base, out)
            return
        sz = self.scalar_bytes(base)
        out += [0] * ((sz + 3) // 4 if sz else 1)

    def zero_struct_words(self, ty, out=None):
        if out is None:
            out = []
        for var in ty.variables:
            if var.name in ('sType', 'pNext'):
                continue
            self.zero_member_words(var, out)
        return out

    def profile_block(self, words, ty):
        # Intern by both supported variants: unrelated constants may
        # match the default profile but not its four-lane specialization.
        four = self.profile_words(ty, lanes=4)
        eight = self.profile_words(ty, lanes=8)
        key = tuple(zip(words, four, eight, strict=True))
        if key not in self.profile_words_idx:
            base = len(self.profile_words_pool)
            self.profile_words_idx[key] = base
            self.profile_words_pool.extend(words)
            for i, (_, a, b) in enumerate(key):
                if a != b:
                    self.profile_lane_words[base + i] = (a, b)
        return self.profile_words_idx[key]

    def profile_words(self, ty, *, lanes=None):
        p = self.profile
        name = ty.name
        if name == 'VkPhysicalDeviceFeatures':
            feats = p.get('features', {})
            return [1 if feats.get(v.name, False) else 0
                    for v in ty.variables]
        if name == 'VkPhysicalDeviceLimits':
            lim = p.get('limits', {})
            out = []
            for v in ty.variables:
                val = lim.get(v.name, 0)
                if v.ty.is_static_array():
                    dim_s = v.ty.static_array_size()
                    try:
                        dim = int(str(dim_s), 0)
                    except ValueError:
                        dim = self.const_int(dim_s)
                    seq = val if isinstance(val, list) else [0] * dim
                    seq = (seq + [0] * dim)[:dim]
                    out += [dim, 0]
                    for x in seq:
                        out += self.num_words(v.ty.base, x)
                else:
                    out += self.num_words(v.ty.base, val)
            return out
        if name == 'VkPhysicalDeviceSparseProperties':
            return [0] * 5
        if name == 'VkPhysicalDeviceMemoryProperties':
            mem = p.get('memory', {})
            mpf = self.enum_ints('VkMemoryPropertyFlagBits')
            mhf = self.enum_ints('VkMemoryHeapFlagBits')
            def mp(v):
                r = 0
                for t in v.split('|'):
                    r |= mpf['VK_MEMORY_PROPERTY_' + t + '_BIT']
                return r
            def mh(v):
                r = 0
                for t in v.split('|'):
                    r |= mhf['VK_MEMORY_HEAP_' + t + '_BIT']
                return r
            # §12.3 C: two heaps — type 0 on heap 0 (private arena,
            # eager), type 1 on heap 1 (guest span, lazy until MAP_BLOB)
            words = [2, 32, 0,
                     mp(mem.get('type0_flags', 'DEVICE_LOCAL')),
                     int(mem.get('type0_heap', 0)),
                     mp(mem.get('type1_flags',
                                'DEVICE_LOCAL|HOST_VISIBLE|'
                                'HOST_COHERENT')),
                     int(mem.get('type1_heap', 1))]
            words += [0, 0] * 30
            nh = 2 if int(mem.get('heap1_size', 0)) else 1
            words += [nh, 16, 0]
            size = int(mem.get('heap0_size', 0))
            words += [size & 0xFFFFFFFF, (size >> 32) & 0xFFFFFFFF,
                      mh('DEVICE_LOCAL')]
            if nh > 1:
                size = int(mem.get('heap1_size', 0))
                words += [size & 0xFFFFFFFF,
                          (size >> 32) & 0xFFFFFFFF,
                          mh('DEVICE_LOCAL')]
            words += [0, 0, 0] * (16 - nh)
            return words
        if name == 'VkQueueFamilyProperties':
            q = p.get('queue_family0', {})
            qf = self.enum_ints('VkQueueFlagBits')
            v = 0
            for t in str(q.get('queueFlags', '')).split('|'):
                v |= qf['VK_QUEUE_' + t + '_BIT']
            g = q.get('minImageTransferGranularity', [0, 0, 0])
            return [v, int(q.get('queueCount', 0)),
                    int(q.get('timestampValidBits', 0)),
                    int(g[0]), int(g[1]), int(g[2])]
        if name == 'VkPhysicalDeviceProperties':
            d = p.get('device', {})
            ver = str(d.get('apiVersion', '0.0.0')).split('.')
            api = (int(ver[0]) << 22) | (int(ver[1]) << 12) | int(ver[2])
            dt = self.enum_ints('VkPhysicalDeviceType')
            words = [api, int(d.get('driverVersion', 0)),
                     int(d.get('vendorID', 0)), int(d.get('deviceID', 0)),
                     dt['VK_PHYSICAL_DEVICE_TYPE_' +
                        str(d.get('deviceType', 'OTHER'))]]
            nm = str(d.get('deviceName', '')).encode()[:255]
            nm += b'\0' * (256 - len(nm))
            words += [256, 0]
            for i in range(0, 256, 4):
                words.append(int.from_bytes(nm[i:i + 4], 'little'))
            words += [16, 0]
            words += [0] * 4
            words += self.profile_words(
                self.reg.type_table['VkPhysicalDeviceLimits'])
            words += self.profile_words(
                self.reg.type_table['VkPhysicalDeviceSparseProperties'])
            return words
        # 3d-b: chained reply property structs.  Static device constants
        # become RCONST blocks (positional exec words would otherwise
        # carry VkPhysicalDeviceProperties garbage).
        if name == 'VkPhysicalDeviceIDProperties':
            # {uuid u64-markered arrays, nodeMask, luidValid} — zeros;
            # Mesa derives the real UUIDs itself by hashing
            # pipelineCacheUUID + vendorID + deviceID + driverName.
            # The array_size markers are ELEMENT counts on the wire
            # (vn_decode_array_size fatals on any other value):
            # VK_UUID_SIZE 16 / VK_LUID_SIZE 8.
            return [16, 0] + [0] * 4 + [16, 0] + [0] * 4 \
                + [8, 0] + [0] * 2 + [0, 0]
        if name == 'VkPhysicalDeviceMaintenance3Properties':
            m3 = p.get('maintenance3', {})
            sz = int(m3.get('maxMemoryAllocationSize', 0))
            return [int(m3.get('maxPerSetDescriptors', 0)),
                    sz & 0xFFFFFFFF, (sz >> 32) & 0xFFFFFFFF]
        if name == 'VkPhysicalDeviceMultiviewProperties':
            mv = p.get('multiview', {})
            return [int(mv.get('maxMultiviewViewCount', 0)),
                    int(mv.get('maxMultiviewInstanceIndex', 0))]
        if name == 'VkPhysicalDevicePointClippingProperties':
            # VK_POINT_CLIPPING_BEHAVIOR_ALL_CLIP_PLANES
            return [0]
        if name == 'VkPhysicalDeviceSubgroupProperties':
            sg = p.get('subgroup', {})
            stg = self.enum_ints('VkShaderStageFlagBits')
            sop = self.enum_ints('VkSubgroupFeatureFlagBits')
            sv = 0
            for t in str(sg.get('supportedStages', 'COMPUTE'))\
                    .split('|'):
                sv |= stg['VK_SHADER_STAGE_' + t + '_BIT']
            ov = 0
            for t in str(sg.get('supportedOperations', 'BASIC'))\
                    .split('|'):
                ov |= sop['VK_SUBGROUP_FEATURE_' + t + '_BIT']
            return [lanes if lanes is not None else int(sg.get('subgroupSize', 8)),
                    sv, ov,
                    1 if sg.get('quadOperationsInAllStages', False)
                    else 0]
        if name in (
            'VkPhysicalDeviceVulkan11Properties',
            'VkPhysicalDeviceVulkan12Properties',
            'VkPhysicalDeviceVulkan13Properties',
            'VkPhysicalDeviceVulkan14Properties',
            'VkPhysicalDeviceTimelineSemaphoreProperties',
            'VkPhysicalDeviceMaintenance4Properties',
            'VkPhysicalDeviceMaintenance5Properties',
            'VkPhysicalDeviceMaintenance6Properties',
            'VkPhysicalDevicePushDescriptorProperties',
            'VkPhysicalDeviceLineRasterizationProperties',
            'VkPhysicalDeviceVertexAttributeDivisorProperties',
            'VkPhysicalDeviceSubgroupSizeControlProperties',
            'VkPhysicalDeviceDepthStencilResolveProperties',
            'VkPhysicalDeviceHostImageCopyProperties',
            'VkPhysicalDeviceInlineUniformBlockProperties',
            'VkPhysicalDeviceFloatControlsProperties',
            'VkPhysicalDeviceDescriptorIndexingProperties',
        ):
            return self.rollup_prop_words(ty, lanes=lanes)
        # 3d-b: profile 'zero_bodies' allowlist — non-bool chained
        # property structs whose truthful answer is all zeros.
        if name in self.profile.get('zero_bodies', []):
            zn = self.struct_words(ty)
            if zn is not None:
                return self.zero_struct_words(ty)
        # all-bool feature structs (chained onto *Features2): populate
        # every VkBool32 member directly from profile [features] so
        # VkPhysicalDeviceVulkan11/12/13/14Features and individual
        # KHR/EXT feature structs always agree with request validation.
        members = [v for v in ty.variables
                   if v.name not in ('sType', 'pNext')]
        if members and all(v.ty.base.name == 'VkBool32' for v in members):
            feats = p.get('features', {})
            return [1 if feats.get(v.name, False) else 0 for v in members]
        return None

    def rollup_prop_words(self, ty, *, lanes=None):
        """Generate wire words for Vulkan 1.1-1.4 property rollup and
        extension property structs from profile sections."""
        p = self.profile
        lim = p.get('limits', {})
        sg = p.get('subgroup', {})
        mv = p.get('multiview', {})
        m3 = p.get('maintenance3', {})
        vp = p.get('properties', {})
        stg = self.enum_ints('VkShaderStageFlagBits')
        sop = self.enum_ints('VkSubgroupFeatureFlagBits')
        sv = 0
        for t in str(sg.get('supportedStages', 'COMPUTE')).split('|'):
            if t:
                sv |= stg['VK_SHADER_STAGE_' + t + '_BIT']
        ov = 0
        for t in str(sg.get('supportedOperations', 'BASIC')).split('|'):
            if t:
                ov |= sop['VK_SUBGROUP_FEATURE_' + t + '_BIT']
        sg_size = lanes if lanes is not None else int(sg.get('subgroupSize', 8))
        vals = {
            # 1.1 rollup
            'subgroupSize': sg_size,
            'subgroupSupportedStages': sv,
            'subgroupSupportedOperations': ov,
            'subgroupQuadOperationsInAllStages':
                1 if sg.get('quadOperationsInAllStages', False) else 0,
            'pointClippingBehavior': 0,
            'maxMultiviewViewCount': int(mv.get('maxMultiviewViewCount', 6)),
            'maxMultiviewInstanceIndex':
                int(mv.get('maxMultiviewInstanceIndex', 0x07FFFFFF)),
            'protectedNoFault': 0,
            'maxPerSetDescriptors': int(m3.get('maxPerSetDescriptors', 4096)),
            'maxMemoryAllocationSize':
                int(m3.get('maxMemoryAllocationSize', 0x2000000)),
            # 1.2 rollup
            'maxTimelineSemaphoreValueDifference':
                int(vp.get('maxTimelineSemaphoreValueDifference',
                           0x7FFFFFFF)),
            'framebufferIntegerColorSampleCounts':
                int(lim.get('framebufferColorSampleCounts', 1)),
            'supportedDepthResolveModes':
                int(vp.get('supportedDepthResolveModes', 1)),
            'supportedStencilResolveModes':
                int(vp.get('supportedStencilResolveModes', 1)),
            'independentResolveNone':
                1 if vp.get('independentResolveNone', False) else 0,
            'independentResolve':
                1 if vp.get('independentResolve', False) else 0,
            'denormBehaviorIndependence': 0,
            'roundingModeIndependence': 0,
            'shaderSignedZeroInfNanPreserveFloat32': 1,
            'shaderRoundingModeRTEFloat32': 1,
            # 1.3 rollup
            'minSubgroupSize': sg_size,
            'maxSubgroupSize': sg_size,
            'maxComputeWorkgroupSubgroups':
                int(lim.get('maxComputeWorkGroupInvocations', 256)) // sg_size,
            'requiredSubgroupSizeStages': sv,
            'maxInlineUniformBlockSize':
                int(vp.get('maxInlineUniformBlockSize', 256)),
            'maxPerStageDescriptorInlineUniformBlocks':
                int(vp.get('maxPerStageDescriptorInlineUniformBlocks', 4)),
            'maxPerStageDescriptorUpdateAfterBindInlineUniformBlocks':
                int(vp.get('maxPerStageDescriptorInlineUniformBlocks', 4)),
            'maxDescriptorSetInlineUniformBlocks':
                int(vp.get('maxDescriptorSetInlineUniformBlocks', 4)),
            'maxDescriptorSetUpdateAfterBindInlineUniformBlocks':
                int(vp.get('maxDescriptorSetInlineUniformBlocks', 4)),
            'maxInlineUniformTotalSize':
                int(vp.get('maxInlineUniformTotalSize', 256)),
            'storageTexelBufferOffsetAlignmentBytes':
                int(lim.get('minTexelBufferOffsetAlignment', 16)),
            'storageTexelBufferOffsetSingleTexelAlignment': 1,
            'uniformTexelBufferOffsetAlignmentBytes':
                int(lim.get('minTexelBufferOffsetAlignment', 16)),
            'uniformTexelBufferOffsetSingleTexelAlignment': 1,
            'maxBufferSize': int(vp.get('maxBufferSize', 0x40000000)),
            # 1.4 rollup
            'lineSubPixelPrecisionBits':
                int(lim.get('subPixelPrecisionBits', 8)),
            'maxVertexAttribDivisor':
                int(vp.get('maxVertexAttribDivisor', 0xFFFFFFFF)),
            'supportsNonZeroFirstInstance': 1,
            'maxPushDescriptors': int(vp.get('maxPushDescriptors', 32)),
            'dynamicRenderingLocalReadDepthStencilAttachments': 1,
            'dynamicRenderingLocalReadMultisampledAttachments': 0,
            'earlyFragmentMultisampleCoverageAfterSampleCounting': 0,
            'earlyFragmentSampleMaskTestBeforeSampleCounting': 0,
            'depthStencilSwizzleOneSupport': 1,
            'polygonModePointSize': 1,
            'nonStrictSinglePixelWideLinesUseParallelogram': 0,
            'nonStrictWideLinesUseParallelogram': 0,
            'blockTexelViewCompatibleMultipleLayers': 0,
            'maxCombinedImageSamplerDescriptorCount': 1,
            'fragmentShadingRateClampCombinerInputs': 0,
            'identicalMemoryTypeRequirements': 1,
        }
        # allow [properties] overrides for any scalar field
        for k, v in vp.items():
            if k in ('subgroupSize', 'minSubgroupSize', 'maxSubgroupSize',
                     'maxComputeWorkgroupSubgroups'):
                continue
            if isinstance(v, bool):
                vals[k] = 1 if v else 0
            elif isinstance(v, int):
                vals[k] = v
        out = []
        for var in ty.variables:
            if var.name in ('sType', 'pNext'):
                continue
            if var.is_dynamic_array() or var.ty.is_pointer():
                # null pointer wire encoding when count is 0
                out += [0, 0]
                continue
            if var.ty.is_static_array() or var.ty.base.category in (
                    vkxml.VkType.STRUCT, vkxml.VkType.UNION):
                self.zero_member_words(var, out)
                continue
            out += self.num_words(var.ty.base, vals.get(var.name, 0))
        return out

    def capset_words(self):
        """struct virgl_renderer_capset_venus (Mesa 26.0.8
        src/virtio/virtio-gpu/venus_hw.h): 7 fixed u32 fields with
        vk_extension_mask1[32] between supports_blob_id_0 and
        allow_vk_wait_syncs -> 40 words / 160 bytes."""
        import re
        c = self.profile.get('capset_venus', {})
        m = re.search(r'VK_MAKE_API_VERSION\((\d+),\s*(\d+),\s*(\d+),'
                      r'\s*(\d+)\)', self.reg.vk_xml_version)
        variant, maj, mnr, pt = (int(x) for x in m.groups())
        vkxml_ver = (variant << 29) | (maj << 22) | (mnr << 12) | pt
        mask = [0] * 32
        mask[0] = int(c.get('vk_extension_mask1_bit0_valid', 1)) & 1
        return [int(c.get('wire_format_version', 1)),
                vkxml_ver,
                self.api_consts['VK_EXT_COMMAND_SERIALIZATION_SPEC_'
                                 'VERSION'],
                self.api_consts['VK_MESA_VENUS_PROTOCOL_SPEC_VERSION'],
                int(c.get('supports_blob_id_0', 1))] + mask + [
                int(c.get('allow_vk_wait_syncs', 1)),
                int(c.get('supports_multiple_timelines', 1)),
                int(c.get('use_guest_vram', 0))]

    def num_word(self, base, val):
        if base.name == 'float':
            import struct as _s
            return int.from_bytes(_s.pack('<f', float(val)), 'little')
        return int(val) & 0xFFFFFFFF

    def num_words(self, base, val):
        """Profile words for one scalar member: 2 words for 8-byte
        types (VkDeviceSize et al.), else 1."""
        if self.scalar_bytes(base) == 8:
            v = int(val) & 0xFFFFFFFFFFFFFFFF
            return [v & 0xFFFFFFFF, (v >> 32) & 0xFFFFFFFF]
        return [self.num_word(base, val)]

    # ---- 3d-b executor reply constants ----------------------------------------

    def flag_bits(self, names, enum_name, prefix, suffix):
        ei = self.enum_ints(enum_name)
        v = 0
        for t in str(names).split('|'):
            v |= ei[prefix + t + suffix]
        return v

    def ext_props_payload(self):
        """vkEnumerateDeviceExtensionProperties element payload: per
        [device_extensions] entry {u64 256, extensionName[64w],
        specVersion}."""
        payload = []
        for ename, specv in self.profile.get(
                'device_extensions', {}).items():
            nm = ename.encode()
            assert len(nm) <= 256
            nm += b'\0' * (256 - len(nm))
            payload += [256, 0]
            payload += [int.from_bytes(nm[i:i + 4], 'little')
                        for i in range(0, 256, 4)]
            payload += [int(specv)]
        return payload

    def exec_words_count(self):
        """vnrep exec buffer size in words: profile front + the largest
        REXBUF payload the executor may stage (ext props 67/ext, one
        VkPhysicalDeviceGroupProperties element 71), rounded up to 8."""
        n = max(64, 2 + 71, 2 + len(self.ext_props_payload()))
        return (n + 7) & ~7

    def qf_props(self, section):
        """VkQueueFamilyProperties words for one [queue_familyN]."""
        q = self.profile.get(section, {})
        qf = self.enum_ints('VkQueueFlagBits')
        v = 0
        for t in str(q.get('queueFlags', '')).split('|'):
            if t:
                v |= qf['VK_QUEUE_' + t + '_BIT']
        g = q.get('minImageTransferGranularity', [1, 1, 1])
        return [v, int(q.get('queueCount', 1)),
                int(q.get('timestampValidBits', 0)),
                int(g[0]), int(g[1]), int(g[2])]

    def qf2_elt(self):
        """vkGetPhysicalDeviceQueueFamilyProperties2 reply elements,
        family 0 then family 1.  Each element is
        {sType, u64 NULL pNext, VkQueueFamilyProperties}."""
        st = self.stype_values[
            self.reg.type_table['VkQueueFamilyProperties2'].s_type]
        out = []
        for section in ('queue_family0', 'queue_family1'):
            out += [st, 0, 0] + self.qf_props(section)
        return out

    def pdgrp_elt(self):
        """vkEnumeratePhysicalDeviceGroups reply element for our single
        group: {sType, u64 NULL, 1 device, u64 arr-size, 32 ids,
        no subset}.  The executor patches the first id (word offset
        PDID_OFF) with the registered physical-device id."""
        st = self.stype_values[
            self.reg.type_table[
                'VkPhysicalDeviceGroupProperties'].s_type]
        return [st, 0, 0, 1, 32, 0] + [0] * 64 + [0]

    # element word offset of physicalDevices[0] inside pdgrp_elt
    PDID_OFF = 6

    def fmt3(self):
        """APU_VN_FMT3[256*3]: per VkFormat {linear, optimal, buffer}
        feature masks mirrored from [formats]; unsupported = zeros.
        Columns are independent; a missing field grants no features."""
        fe = self.enum_ints('VkFormat')
        fmt = self.profile.get('formats', {})
        tbl = [0] * 768
        for nm, ent in fmt.items():
            if not isinstance(ent, dict):
                continue
            f = fe.get('VK_FORMAT_' + nm)
            if f is None or not 0 <= f < 256:
                raise ValueError(f'{nm}: outside the dense VkFormat table')
            for column, key in enumerate(('fl', 'f', 'fb')):
                if ent.get(key):
                    tbl[3 * f + column] = self.flag_bits(
                        ent[key], 'VkFormatFeatureFlagBits',
                        'VK_FORMAT_FEATURE_', '_BIT')
        return tbl

    def img_fmt_tables(self):
        """§12.3 5b device format ids.  -> (names, vk2dfmt[256],
        bpp[16], attr[16]).  A [formats] entry earns an id when it
        advertises features, or when it is `wired = 1` (an engine
        consumes the device id but the format properties stay empty —
        D24S8: front-face-only stencil, so no attachment claim); ids
        follow declaration order.  attr packs g6lc_apu_sh_pkg
        APU_IMG_ATTR_*:
        {comps-1[2:0], uint[3], flt[4], half[5], bgr[6], srgb[7]}."""
        fe = self.enum_ints('VkFormat')
        fmt = self.profile.get('formats', {})
        names, vk2dfmt = [], [255] * 256
        bpp, attr = [0] * 64, [0] * 64
        for nm, ent in fmt.items():
            if not isinstance(ent, dict) or not (ent.get('f') or ent.get('fl') or
                                                 ent.get('wired')):
                continue
            f = fe.get('VK_FORMAT_' + nm)
            if f is None:
                continue
            did = len(names)
            assert did < 64, 'device format table overflow'
            names.append(nm)
            vk2dfmt[f] = did
            bpp[did] = int(ent.get('bpp', 4))
            a = (int(ent.get('comps', 4)) - 1) & 7
            if ent.get('uint'):
                a |= 1 << 3
            if ent.get('flt'):
                a |= 1 << 4
            if ent.get('half'):
                a |= 1 << 5
            if ent.get('bgr'):
                a |= 1 << 6
            if ent.get('srgb'):
                a |= 1 << 7
            attr[did] = a
        return names, vk2dfmt, bpp, attr

    def fmt_usage(self, tiling=0):
        """VkImageTiling 0=optimal, 1=linear; property columns are reversed.
        Only the six usage classes supported by image creation are admitted."""
        if tiling not in (0, 1):
            return [0] * 256
        fu = self.enum_ints('VkImageUsageFlagBits')
        f3 = self.fmt3()
        u2f = self.enum_ints('VkFormatFeatureFlagBits')
        usage_to_feature = {
            'VK_IMAGE_USAGE_TRANSFER_SRC_BIT':
                'VK_FORMAT_FEATURE_TRANSFER_SRC_BIT',
            'VK_IMAGE_USAGE_TRANSFER_DST_BIT':
                'VK_FORMAT_FEATURE_TRANSFER_DST_BIT',
            'VK_IMAGE_USAGE_SAMPLED_BIT':
                'VK_FORMAT_FEATURE_SAMPLED_IMAGE_BIT',
            'VK_IMAGE_USAGE_STORAGE_BIT':
                'VK_FORMAT_FEATURE_STORAGE_IMAGE_BIT',
            'VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT':
                'VK_FORMAT_FEATURE_COLOR_ATTACHMENT_BIT',
            'VK_IMAGE_USAGE_DEPTH_STENCIL_ATTACHMENT_BIT':
                'VK_FORMAT_FEATURE_DEPTH_STENCIL_ATTACHMENT_BIT',
        }
        tbl = [0] * 256
        for f in range(256):
            features = f3[3 * f + 1 - tiling]
            m = 0
            for uname, fname in usage_to_feature.items():
                if uname in fu and fname in u2f and \
                        features & u2f[fname]:
                    m |= fu[uname]
            tbl[f] = m
        return tbl

    def imgprops_words(self):
        """vkGetPhysicalDeviceImageFormatProperties2 body for a
        supported 2D image: extent/mip/layers/size/samples."""
        lim = self.profile.get('limits', {})
        ip = self.profile.get('image_format_props', {})
        d2 = int(lim.get('maxImageDimension2D', 4096))
        sz = int(ip.get('maxResourceSize', 0))
        # VkImageFormatProperties field order: extent, mipLevels,
        # arrayLayers, sampleCounts, then 64-bit maxResourceSize.
        return [d2, d2, 1,
                int(ip.get('maxMipLevels', 1)),
                int(ip.get('maxArrayLayers', 1)),
                int(ip.get('sampleCounts', 1)),
                sz & 0xFFFFFFFF, (sz >> 32) & 0xFFFFFFFF]

    # ---- driver ---------------------------------------------------------------

    def read_command_set(self, path):
        names = []
        for line in Path(path).read_text(encoding='utf-8').splitlines():
            line = line.strip()
            if not line or line.startswith('#'):
                continue
            names.append(line)
        return names

    def run(self, cmd_names):
        supported = {t.name: t for t in
                     self.gen.supported_types[vkxml.VkType.COMMAND]}
        unfit = {}
        for name in cmd_names:
            if name not in supported:
                unfit[name] = 'not a supported Venus command'
                continue
            if not self.gen.is_serializable(supported[name]):
                unfit[name] = 'not serializable on the Venus wire'
                continue
            try:
                self.build_command(name)
            except Unfit as e:
                unfit[name] = str(e)
            except Exception as e:  # keep diagnosing the whole set
                unfit[name] = 'error: %r' % e
        # pseudo-kinds for the transport layer (§6b): virtio context
        # objects and mapped blob shmem entries in ObjTab.  Registered
        # last so all vk.xml handle kinds keep their ids.
        self.kind('ApuVirtioCtx')
        self.kind('ApuBlobShmem')
        return unfit

    # ---- ROM assembly ---------------------------------------------------------

    def assemble(self):
        """Lay out programs; returns dict of SV-ready tables."""
        dec = []          # (op,a,b,note)
        mpc_of_prog = {}
        # body programs first (order of discovery), then commands in set order
        for key, prog in self.progs.items():
            if prog is None:
                raise RuntimeError('unbuilt body program %r' % key)
            mpc_of_prog[key] = len(dec)
            dec.extend(prog)
        entry_of_cmd = {}
        for name, prog in self.cmd_progs.items():
            entry_of_cmd[name] = len(dec)
            dec.extend(prog)
        # reply ROM
        rep = []
        mpc_of_rep = {}
        for key, ops in self.reply_progs.items():
            mpc_of_rep[key] = len(rep)
            rep.extend(ops)
        # chain words: pairs {stype,mpc} then a 0 terminator per table
        chain = []
        tbl_off = {}
        for i, tbl in enumerate(self.chain_list):
            tbl_off[i] = len(chain)
            for st, pkey in tbl['entries']:
                target = mpc_of_rep[pkey] if pkey[0] == 'rbody' \
                    else mpc_of_prog[pkey]
                chain.append(st | (target << 32))
            chain.append(0)
        # PNEXT/RCHAIN operands were emitted as table-list indices; patch
        # them to word offsets into APU_VN_CHAIN
        for prog in list(self.progs.values()) + \
                list(self.cmd_progs.values()):
            for op in prog:
                if op[0] == 'PNEXT':
                    op[2] = tbl_off[op[2]]
        for ops in self.reply_progs.values():
            for op in ops:
                if op[0] == 'RCHAIN':
                    op[2] = tbl_off[op[2]]
        return {'dec': dec, 'rep': rep, 'chain': chain,
                'tbl_off': tbl_off,
                'mpc_of_prog': mpc_of_prog, 'mpc_of_rep': mpc_of_rep,
                'entry_of_cmd': entry_of_cmd}


def enc_word(op, a, b):
    return (op << 40) | ((a & 0xFF) << 32) | (b & 0xFFFFFFFF)


def emit_sv(model, asm, profile):
    dec = asm['dec']
    rep = asm['rep']
    chain = asm['chain']
    lines = []
    A = lines.append

    def arr(width, name, size_expr, words, fmt):
        if not words:
            A('  localparam logic [%d:0] %s %s = \'{default: \'0};'
              % (width - 1, name, size_expr))
            return
        A('  localparam logic [%d:0] %s %s = \'{' % (width - 1, name,
                                                    size_expr))
        body = [fmt(w) for w in words]
        for i in range(0, len(body), 4):
            row = body[i:i + 4]
            comma = ',' if i + 4 < len(body) else ''
            A('    ' + ', '.join(row) + comma)
        A('  };')

    A('// Copyright 2026 Etienne Cimon')
    A('// SPDX-License-Identifier: CERN-OHL-S-2.0 OR '
      'LicenseRef-GSys-Commercial')
    A('// GENERATED by corev_apu/apu/tools/gen_vn_tables.py from')
    A('// venus-protocol %s (vk.xml %s). Do not edit.'
      % (VN_PIN, model.reg.vk_xml_version))
    A('// Mesa 26.0.8 vendored headers (banner git-307d2d0b, not public)')
    A('// regenerate identically from this pin except the types_chain.h')
    A('// strict-aliasing cast of upstream 70991d4; wire format identical')
    A('// (log: build-platform/workspace/build/apu-vn/pin-validate.log).')
    A('')
    A('package g6lc_apu_vn_pkg;')
    A('')
    A('  localparam string APU_VN_VKXML = "%s";' % model.reg.vk_xml_version)
    A('')
    # command type params
    for name, info in model.cmd_info.items():
        pname = 'APU_VN_TYPE_' + model.reg.upper_name(name) + '_EXT'
        A('  localparam int %s = %d;' % (pname, info['type_id']))
    A('')
    # kind enum
    A('  typedef enum logic [7:0] {')
    kinds = ['APU_VN_KIND_NONE = 0']
    for i, kn in enumerate(model.kind_names[1:], 1):
        kinds.append('APU_VN_KIND_%s = %d'
                     % (model.reg.upper_name(kn), i))
    for i, k in enumerate(kinds):
        A('    %s%s' % (k, ',' if i < len(kinds) - 1 else ''))
    A('  } apu_vn_kind_e;')
    A('')
    # decode entry table
    max_type = model.reg.max_vk_command_type_value
    A('  localparam int APU_VN_DEC_TYPE_MAX = %d;' % max_type)
    type_to_cmd = {i['type_id']: n for n, i in model.cmd_info.items()}
    entries = []
    for t in range(max_type + 1):
        if t in type_to_cmd:
            entries.append("16'h%04X" % asm['entry_of_cmd'][type_to_cmd[t]])
        else:
            entries.append("16'hFFFF")
    arr(16, 'APU_VN_DEC_ENTRY', '[0:APU_VN_DEC_TYPE_MAX]',
        entries, lambda w: w)
    A('')
    # decode ROM
    A('  localparam int APU_VN_DEC_ROM_WORDS = %d;' % len(dec))
    dec_words = []
    dec_notes = []
    for op, a, b, note, keep in dec:
        dec_words.append(enc_word(DEC_OPS[op], a | (keep << 7), b))
        dec_notes.append('%s a=%d b=0x%X %s%s'
                         % (op, a, b, note, ' KEEP' if keep else ''))
    if dec_words:
        A('  localparam logic [47:0] APU_VN_DEC_ROM '
          '[0:APU_VN_DEC_ROM_WORDS-1] = \'{')
        for i, w in enumerate(dec_words):
            comma = ',' if i < len(dec_words) - 1 else ''
            A("    48'h%012X%s // %s" % (w, comma, dec_notes[i]))
        A('  };')
    A('')
    # reply entry + ROM
    max_rep = max(model.reply_ids.values()) if model.reply_ids else 0
    A('  localparam int APU_VN_REPLY_PROG_MAX = %d;' % max_rep)
    rep_entries = ["16'hFFFF"] * (max_rep + 1)
    for cmd, rid in model.reply_ids.items():
        rep_entries[rid] = "16'h%04X" % asm['mpc_of_rep'][('reply', cmd)]
    arr(16, 'APU_VN_REPLY_ENTRY', '[0:APU_VN_REPLY_PROG_MAX]',
        rep_entries, lambda w: w)
    A('')
    A('  localparam int APU_VN_REPLY_ROM_WORDS = %d;' % len(rep))
    if rep:
        A('  localparam logic [47:0] APU_VN_REPLY_ROM '
          '[0:APU_VN_REPLY_ROM_WORDS-1] = \'{')
        for i, w in enumerate(rep):
            op, a, b, note = w
            comma = ',' if i < len(rep) - 1 else ''
            A("    48'h%012X%s // %s a=%d b=0x%X %s"
              % (enc_word(REP_OPS[op], a, b), comma, op, a, b, note))
        A('  };')
    else:
        A("  localparam logic [47:0] APU_VN_REPLY_ROM "
          "[0:APU_VN_REPLY_ROM_WORDS-1] = '{default: '0};")
    A('')
    # chain table: word = {mpc[47:32], stype[31:0]}
    A('  localparam int APU_VN_CHAIN_WORDS = %d;' % len(chain))
    if chain:
        A('  localparam logic [47:0] APU_VN_CHAIN '
          '[0:APU_VN_CHAIN_WORDS-1] = \'{')
        for i, w in enumerate(chain):
            comma = ',' if i < len(chain) - 1 else ''
            if w == 0:
                A("    48'h0%s // terminator" % comma)
            else:
                st = w & 0xFFFFFFFF
                mpc = (w >> 32) & 0xFFFF
                A("    48'h%012X%s // sType=%d mpc=%d" % (w, comma, st,
                                                          mpc))
        A('  };')
    A('')
    A('  localparam int APU_VN_CONST_WORDS = %d;' % len(model.consts))
    arr(32, 'APU_VN_CONST', '[0:APU_VN_CONST_WORDS-1]',
        model.consts, lambda w: "32'h%08X" % w)
    A('')
    A('  localparam int APU_VN_ARRMETA_WORDS = %d;' % len(model.arr_meta))
    arr(24, 'APU_VN_ARRMETA', '[0:APU_VN_ARRMETA_WORDS-1]',
        model.arr_meta, lambda w: "24'h%06X" % w)
    A('')
    A('  localparam int APU_VN_BLOBMETA_WORDS = %d;'
      % len(model.blob_meta))
    arr(32, 'APU_VN_BLOBMETA', '[0:APU_VN_BLOBMETA_WORDS-1]',
        model.blob_meta, lambda w: "32'h%08X" % w)
    A('')
    A('  localparam int APU_VN_PROFILE_WORDS = %d;'
      % len(model.profile_words_pool))
    arr(32, 'APU_VN_PROFILE', '[0:APU_VN_PROFILE_WORDS-1]',
        model.profile_words_pool, lambda w: "32'h%08X" % w)
    A('  // Specialize the existing RCONST ROM at elaboration, not on the reply path.')
    A('  typedef logic [31:0] apu_vn_profile_t [0:APU_VN_PROFILE_WORDS-1];')
    A('  function automatic apu_vn_profile_t apu_vn_profile(input int unsigned lanes);')
    A('    apu_vn_profile_t words;')
    A('    words = APU_VN_PROFILE;')
    for idx, (four, eight) in sorted(model.profile_lane_words.items()):
        A(f'    words[{idx}] = (lanes == 4) ? 32\'d{four} : 32\'d{eight};')
    A('    return words;')
    A('  endfunction')
    A('')
    # Venus capset (6b): virgl_renderer_capset_venus from Mesa 26.0.8
    # venus_hw.h — 40 words / 160 bytes, served by vgctl on GET_CAPSET.
    cap = model.capset_words()
    A('  localparam int APU_VN_CAPSET_WORDS = %d;' % len(cap))
    arr(32, 'APU_VN_CAPSET', '[0:APU_VN_CAPSET_WORDS-1]',
        cap, lambda w: "32'h%08X" % w)
    A('')

    def packed(width, name, words):
        """Packed concat literal, word 0 at bits [31:0] (SV lists MSB
        first)."""
        if not words:
            A('  localparam logic [%d:0] %s = %d\'h0;'
              % (width - 1, name, width))
            return
        A('  localparam logic [%d:0] %s = {' % (width - 1, name))
        body = ["32'h%08X" % (w & 0xFFFFFFFF) for w in reversed(words)]
        for i in range(0, len(body), 4):
            row = body[i:i + 4]
            comma = ',' if i + 4 < len(body) else ''
            A('    ' + ', '.join(row) + comma)
        A('  };')

    # 3d-b: device extension table for
    # vkEnumerateDeviceExtensionProperties (REXBUF element payload).
    ep = model.ext_props_payload()
    A('  localparam int APU_VN_DEV_EXT_COUNT = %d;'
      % len(model.profile.get('device_extensions', {})))
    A('  localparam int APU_VN_EXT_PROPS_WORDS = %d;' % len(ep))
    packed(len(ep) * 32 or 32, 'APU_VN_EXT_PROPS', ep)
    A('')
    # vnrep exec buffer depth: profile front + largest staged REXBUF
    A('  localparam int APU_VN_EXEC_WORDS = %d;'
      % model.exec_words_count())
    A('')
    # single-queue-family reply skeletons (word 0 at [31:0])
    packed(len(model.qf2_elt()) * 32, 'APU_VN_QF2_ELT', model.qf2_elt())
    ge = model.pdgrp_elt()
    packed(len(ge) * 32, 'APU_VN_PDGRP_ELT', ge)
    A('  localparam int APU_VN_PDGRP_PD_LO = %d;'
      % (2 + Model.PDID_OFF))
    A('  localparam int APU_VN_PDGRP_PD_HI = %d;'
      % (3 + Model.PDID_OFF))
    A('')
    packed(len(model.imgprops_words()) * 32, 'APU_VN_IMGPROPS',
           model.imgprops_words())
    A('')
    f3 = model.fmt3()
    A('  localparam int APU_VN_FMT3_WORDS = %d;' % len(f3))
    arr(32, 'APU_VN_FMT3', '[0:APU_VN_FMT3_WORDS-1]',
        f3, lambda w: "32'h%08X" % w)
    A('  // Do not alias extension VkFormat values onto core formats.')
    A('  function automatic logic [95:0] f_vn_fmt_props(input logic [31:0] fmt);')
    A('    int unsigned base;')
    A("    if (|fmt[31:8]) return '0;")
    A("    base = 3 * int'(fmt[7:0]);")
    A('    return {APU_VN_FMT3[base+2], APU_VN_FMT3[base+1], APU_VN_FMT3[base]};')
    A('  endfunction')
    A('')
    # One row per VkFormat, with adjacent 6-bit usage masks.
    fu = [optimal | (linear << 6) for optimal, linear in
          zip(model.fmt_usage(0), model.fmt_usage(1), strict=True)]
    A('  localparam int APU_VN_FMT_USAGE_WORDS = %d;' % len(fu))
    arr(12, 'APU_VN_FMT_USAGE', '[0:APU_VN_FMT_USAGE_WORDS-1]',
        fu, lambda w: "12'h%03X" % w)
    A('  function automatic logic f_vn_usage_ok(input logic [31:0] fmt, tiling, usage);')
    A('    logic [11:0] masks;')
    A('    logic [5:0] allowed;')
    A('    masks = APU_VN_FMT_USAGE[fmt[7:0]];')
    A('    allowed = tiling[0] ? masks[11:6] : masks[5:0];')
    A("    return !(|fmt[31:8]) && !(|tiling[31:1]) && (|usage) &&")
    A("           !(|usage[31:6]) && !(|(usage[5:0] & ~allowed));")
    A('  endfunction')
    A('')
    # §12.3 5b device-format tables: VkFormat -> APU_IMG_FMT_* id (255 =
    # unsupported), bytes-per-texel and attribute byte per id
    fnames, v2d, fbpp, fattr = model.img_fmt_tables()
    for i, nm in enumerate(fnames):
        A('  localparam int APU_IMG_FMT_%s = %d;' % (nm, i))
    A('  localparam int APU_IMG_FMT_COUNT = %d;' % len(fnames))
    A('  localparam int APU_IMG_FMT_NONE = 255;')
    A('')
    arr(8, 'APU_VN_IMG_FMT', '[0:255]',
        v2d, lambda w: "8'h%02X" % w)
    A('')
    arr(8, 'APU_VN_IMG_BPP', '[0:63]',
        fbpp, lambda w: "8'h%02X" % w)
    A('')
    arr(8, 'APU_VN_IMG_ATTR', '[0:63]',
        fattr, lambda w: "8'h%02X" % w)
    A('')
    # Low-FO4 O(1) format property bitmaps, BPP shift LUT & BC codec LUT (Plan Pass P3 Step 2)
    bc_mask = srgb_mask = bgr_mask = uint_mask = flt_mask = half_mask = depth_mask = 0
    bc_lut = [0] * 64
    bpp_sh_lut = [0] * 64
    comps_lut = [4] * 64
    bc_map = {
        'BC1_RGB_UNORM_BLOCK': 0, 'BC1_RGB_SRGB_BLOCK': 0,
        'BC1_RGBA_UNORM_BLOCK': 1, 'BC1_RGBA_SRGB_BLOCK': 1,
        'BC2_UNORM_BLOCK': 2, 'BC2_SRGB_BLOCK': 2,
        'BC3_UNORM_BLOCK': 3, 'BC3_SRGB_BLOCK': 3,
        'BC4_UNORM_BLOCK': 4, 'BC4_SNORM_BLOCK': 5,
        'BC5_UNORM_BLOCK': 6, 'BC5_SNORM_BLOCK': 7,
        'BC6H_UFLOAT_BLOCK': 8, 'BC6H_SFLOAT_BLOCK': 9,
        'BC7_UNORM_BLOCK': 10, 'BC7_SRGB_BLOCK': 10,
    }
    fmt_cfg = model.profile.get('formats', {})
    for i, nm in enumerate(fnames):
        if i >= 64:
            continue
        ent = fmt_cfg.get(nm, {}) if isinstance(fmt_cfg.get(nm), dict) else {}
        bp = fbpp[i]
        bpp_sh_lut[i] = 4 if bp >= 16 else 3 if bp >= 8 else 2 if bp >= 4 else 1 if bp >= 2 else 0
        comps_lut[i] = int(ent.get('comps', 4)) & 7
        if nm in bc_map:
            bc_mask |= (1 << i)
            bc_lut[i] = bc_map[nm]
        if int(ent.get('srgb', 0)) or 'SRGB' in nm:
            srgb_mask |= (1 << i)
        if int(ent.get('bgr', 0)) or nm.startswith('B8G8R8'):
            bgr_mask |= (1 << i)
        if int(ent.get('uint', 0)):
            uint_mask |= (1 << i)
        if int(ent.get('flt', 0)):
            flt_mask |= (1 << i)
        if int(ent.get('half', 0)):
            half_mask |= (1 << i)
        if nm.startswith('D16_') or nm.startswith('D24_') or nm.startswith('D32_') or nm.startswith('X8_D24_'):
            depth_mask |= (1 << i)
    A("  localparam logic [63:0] APU_VN_IMG_IS_BC    = 64'h%016X;" % bc_mask)
    A("  localparam logic [63:0] APU_VN_IMG_IS_SRGB  = 64'h%016X;" % srgb_mask)
    A("  localparam logic [63:0] APU_VN_IMG_IS_BGR   = 64'h%016X;" % bgr_mask)
    A("  localparam logic [63:0] APU_VN_IMG_IS_UINT  = 64'h%016X;" % uint_mask)
    A("  localparam logic [63:0] APU_VN_IMG_IS_FLT   = 64'h%016X;" % flt_mask)
    A("  localparam logic [63:0] APU_VN_IMG_IS_HALF  = 64'h%016X;" % half_mask)
    A("  localparam logic [63:0] APU_VN_IMG_IS_DEPTH = 64'h%016X;" % depth_mask)
    arr(4, 'APU_VN_IMG_BC_CODEC', '[0:63]', bc_lut, lambda w: "4'd%d" % w)
    arr(3, 'APU_VN_IMG_BPP_SH',   '[0:63]', bpp_sh_lut, lambda w: "3'd%d" % w)
    arr(3, 'APU_VN_IMG_COMPS',    '[0:63]', comps_lut, lambda w: "3'd%d" % w)
    A('  function automatic logic f_vn_img_is_srgb(input logic [7:0] f);')
    A("    return (f[7:6] == 2'b00) && APU_VN_IMG_IS_SRGB[f[5:0]];")
    A('  endfunction')
    A('  function automatic logic f_vn_img_is_bgr(input logic [7:0] f);')
    A("    return (f[7:6] == 2'b00) && APU_VN_IMG_IS_BGR[f[5:0]];")
    A('  endfunction')
    A('  function automatic logic f_vn_img_is_bc(input logic [7:0] f);')
    A("    return (f[7:6] == 2'b00) && APU_VN_IMG_IS_BC[f[5:0]];")
    A('  endfunction')
    A('  function automatic logic [2:0] f_vn_img_bpp_sh(input logic [7:0] f);')
    A("    return (f[7:6] == 2'b00) ? APU_VN_IMG_BPP_SH[f[5:0]] : 3'd2;")
    A('  endfunction')
    A('')
    # sType ids for every generated chain-table node + profile-declared
    # names — executors match rec['chain'] sTypes against these
    for n in model.profile.get('named_stypes', []):
        sty = model.reg.type_table[n].s_type
        model.named_stypes[n] = model.stype_values[sty]
    for n, st in sorted(model.named_stypes.items()):
        A('  localparam int APU_VN_STYPE_%s = %d;'
          % (model.reg.upper_name(n), st))
    A('')
    # profile-declared captured member slots (op_q.imm indices)
    for path, slot in sorted(model.cval_named.items()):
        n = '_'.join(
            model.reg.upper_name(t)
            for t in path.replace('[0]', '').split('.'))
        A('  localparam int APU_VN_CVAL_%s = %d;' % (n, slot))
    A('')
    # generated index widths (clog2 of each table's word count); RTL must
    # index generated ROMs/tables through these, not hard-coded slices
    A('  localparam int APU_VN_DEC_MPC_AW = '
      '$clog2(APU_VN_DEC_ROM_WORDS);')
    A('  localparam int APU_VN_REPLY_MPC_AW = '
      '$clog2(APU_VN_REPLY_ROM_WORDS);')
    A('  localparam int APU_VN_CHAIN_AW = $clog2(APU_VN_CHAIN_WORDS);')
    A('  localparam int APU_VN_CONST_AW = $clog2(APU_VN_CONST_WORDS);')
    A('  localparam int APU_VN_ARRMETA_AW = '
      '$clog2(APU_VN_ARRMETA_WORDS);')
    A('  localparam int APU_VN_BLOBMETA_AW = '
      '$clog2(APU_VN_BLOBMETA_WORDS);')
    A('  localparam int APU_VN_PROFILE_AW = '
      '$clog2(APU_VN_PROFILE_WORDS);')
    A('')
    # action table (design doc 4c): one packed record per command type
    A('  typedef enum logic [%d:0] {' % (ACT_BITS - 1))
    for i, cls in enumerate(ACT_CLASSES):
        A('    APU_VN_ACT_%s = %d%s'
          % (cls, i, ',' if i < len(ACT_CLASSES) - 1 else ''))
    A('  } apu_vn_act_e;')
    A('  localparam logic [7:0] APU_VN_ACT_F_REPLY = 8\'h%02X;'
      % ACT_F_REPLY)
    A('  localparam logic [2:0] APU_VN_QSLOT_NONE = 3\'h7;')
    A('  typedef struct packed {')
    A('    apu_vn_act_e act_class;')
    A('    logic [5:0]  obj_kind;')
    A('    logic [2:0]  parent_qslot;')
    A('    logic [2:0]  cmdbuf_qslot;')
    A('    logic [7:0]  flags;')
    A('  } apu_vn_act_t;')
    act_words = []
    act_notes = []
    for t in range(max_type + 1):
        if t in type_to_cmd:
            a = model.cmd_info[type_to_cmd[t]]['act']
            w = (ACT_CLASSES.index(a['class']) << 20) | \
                ((a['obj_kind'] & 0x3F) << 14) | \
                ((a['parent_q'] & 7) << 11) | \
                ((a['cb_q'] & 7) << 8) | (a['flags'] & 0xFF)
            act_words.append("%d'h%07X" % (ACT_W, w))
            act_notes.append('%s kind=%d pq=%d cq=%d f=%02X'
                             % (a['class'], a['obj_kind'], a['parent_q'],
                                a['cb_q'], a['flags']))
        else:
            act_words.append("%d'h0000000" % ACT_W)
            act_notes.append('unsupported')
    if act_words:
        A('  localparam apu_vn_act_t APU_VN_ACT '
          '[0:APU_VN_DEC_TYPE_MAX] = \'{')
        for i, w in enumerate(act_words):
            comma = ',' if i < len(act_words) - 1 else ''
            A('    %s%s // %s' % (w, comma, act_notes[i]))
        A('  };')
    A('')
    # decode fault classes and the decoded-operation record
    A('  typedef enum logic [3:0] {')
    A('    APU_VN_FAULT_NONE = 0,')
    A('    APU_VN_FAULT_UNKNOWN_TYPE = 1,')
    A('    APU_VN_FAULT_STYPE = 2,')
    A('    APU_VN_FAULT_PNEXT = 3,')
    A('    APU_VN_FAULT_FLAGS = 4,')
    A('    APU_VN_FAULT_BOUND = 5,')
    A('    APU_VN_FAULT_HANDLE_ZERO = 6,')
    A('    APU_VN_FAULT_LOOP = 7,')
    A('    APU_VN_FAULT_ROM = 8,')
    A('    APU_VN_FAULT_PAYLOAD = 9')
    A('  } apu_vn_fault_e;')
    A('')
    A('  typedef enum logic [2:0] {')
    A('    APU_VN_ROLE_LOOKUP = 0,')
    A('    APU_VN_ROLE_NEW = 1,')
    A('    APU_VN_ROLE_RETIRE = 2,')
    A('    APU_VN_ROLE_OPTIONAL = 3')
    A('  } apu_vn_role_e;')
    A('')
    A('  typedef struct packed {')
    A('    logic [15:0] off;')
    A('    logic [16:0] words;')
    A('  } apu_vn_blob_t;')
    A('')
    A('  typedef struct {')
    A('    logic [31:0] cmd_type;')
    A('    logic [31:0] cmd_flags;')
    A('    logic [63:0] q [8];')
    A('    logic [5:0]  qkind [8];')
    A('    logic [2:0]  qrole [8];')
    A('    logic [7:0]  qv;')
    A('    logic [31:0] imm [16];')
    A('    logic [15:0] immv;')
    A('    logic [31:0] cnt [4];')
    A('    apu_vn_blob_t blob [2];')
    A('    logic [7:0]  pres;')
    A('    logic [15:0] chain [8];')
    A('    logic [3:0]  chain_n;')
    A('    logic [5:0]  obj_kind;')
    A('    logic [7:0]  reply_prog;')
    A('    logic [15:0] words;')
    A('    apu_vn_fault_e fault;')
    A('    logic [15:0] fault_word;')
    A('    logic [31:0] fault_val;')
    A('    logic [15:0] pay_words;')
    A('  } apu_vn_op_t;')
    A('')
    A('endpackage')
    A('')
    return '\n'.join(lines)


def emit_md(model, asm, unfit):
    out = []
    A = out.append
    A('# g6lc_apu_vn_pkg generated tables')
    A('')
    A('Generated by `corev_apu/apu/tools/gen_vn_tables.py` from '
      'specs/venus-protocol `%s` (vk.xml %s).  Do not edit.'
      % (VN_PIN, model.reg.vk_xml_version))
    A('')
    A('Mesa 26.0.8 vendored headers (banner git-307d2d0b, not public) '
      'regenerate identically from this pin except the `types_chain.h` '
      'strict-aliasing cast of upstream 70991d4; wire format identical '
      '(log: `build-platform/workspace/build/apu-vn/pin-validate.log`).')
    A('')
    A('Decode ROM %d words; reply ROM %d words; chain table %d words; '
      'const pool %d words; profile %d words.'
      % (len(asm['dec']), len(asm['rep']), len(asm['chain']),
         len(model.consts), len(model.profile_words_pool)))
    A('')
    A('## Slot map legend')
    A('')
    A('- `q[i]` = u64/handle slot; `imm[i]` = u32 slot; `cnt[i]` = array '
      'count; `pres[i]` = pointer-presence bit; `blob[i]` = {offset,words}; '
      '`0xFF`/q7/pres7 = discard or in-element scratch (executor re-walks '
      'the stream for element data).')
    A('- `RET` ends a chain-body (pNext node) program and returns to the '
      'caller program; `END` ends a command program and selects the reply.')
    A('- `CHECK` reads one word and faults (`STYPE` class) unless it equals '
      'the constant; unions carry a u32 default-tag word checked this way '
      '(Mesa emits `vn_encode_uint32_t(&tag)` before the default member).')
    A('- `PTR` on an in/out scalar (a `var_out` that is also a `var_in` '
      'len-target, e.g. `vkEnumeratePhysicalDevices::pPhysicalDeviceCount`) '
      'is followed by the pointee program; a pure-out scalar is presence '
      'only (`vkEnumerateInstanceVersion::pApiVersion`).')
    A('- `BLOB` on an out blob (`vkGetQueryPoolResults::pData`) has '
      'elem_bytes=0: only the u64 byte count is consumed, no payload.')
    A('')
    A('## `.exp` expected-record format')
    A('')
    A('`verif/tb/apu/vn_vectors/*.exp` is `$readmemh`-able: one 32-bit '
      'hex word per line, **591 words per instance**: a 2-word header '
      '`{cs_base, cs_len}` (word offset of the instance\'s type word in '
      '`.hex`, and its word length), a fixed 77-word `apu_vn_op_t` '
      'record, and a fixed 512-word payload region:')
    A('')
    A('| word | field |')
    A('|---|---|')
    A('| 0 | cmd_type |')
    A('| 1 | cmd_flags |')
    A('| 2-17 | q[0..7] (lo,hi) |')
    A('| 18-25 | qkind[0..7] |')
    A('| 26-33 | qrole[0..7] |')
    A('| 34 | qv |')
    A('| 35-50 | imm[0..15] |')
    A('| 51 | immv |')
    A('| 52-55 | cnt[0..3] |')
    A('| 56-59 | blob0.off, blob0.words, blob1.off, blob1.words |')
    A('| 60 | pres |')
    A('| 61-68 | chain[0..7] (APU_VN_CHAIN word index of the matched pair) |')
    A('| 69 | chain_n |')
    A('| 70 | obj_kind |')
    A('| 71 | reply_prog |')
    A('| 72 | words (consumed incl. type+flags) |')
    A('| 73 | fault |')
    A('| 74 | fault_word |')
    A('| 75 | fault_val |')
    A('| 76 | pay_words (KEEP words streamed on the pay port) |')
    A('| 77-332 | pay[0..255] expected payload stream, zero-padded |')
    A('')
    A('The record stream ends with a 2-word `FFFFFFFF FFFFFFFF` sentinel '
      'in the `cs_base`/`cs_len` slots so a testbench can detect end of '
      'file without knowing the instance count.')
    A('')
    A('Fault enum: 0 NONE, 1 UNKNOWN_TYPE, 2 STYPE, 3 PNEXT, 4 FLAGS, '
      '5 BOUND (incl. truncated stream and count above bound), '
      '6 HANDLE_ZERO, 7 LOOP, 8 ROM, 9 PAYLOAD (staging overflow in the '
      'front-end; not produced by the decoder itself).')
    A('')
    A('## Mesa differential harness')
    A('')
    A('`corev_apu/apu/tools/vn_mesa_diff/vn_mesa_diff.py` re-encodes the '
      'same randomized instances with Mesa\'s vendored C encoders and '
      'compares word-for-word against `vn_golden.py`:')
    A('')
    A('```sh')
    A('python corev_apu/apu/tools/vn_mesa_diff/vn_mesa_diff.py \\')
    A('    --mesa-dir build-platform/workspace/build/apu-vn/mesa-vendored \\')
    A('    --vk-include build-platform/workspace/build/apu-vn/vk-include \\')
    A('    --out-dir build-platform/workspace/build/apu-vn/diff \\')
    A('    --seed 1')
    A('```')
    A('')
    A('The harness compiles with WSL `/usr/bin/gcc` (the Windows host has '
      'no C toolchain) against Mesa\'s 37 vendored headers plus the pin\'s '
      '`include/vulkan` + `include/vk_video` headers fetched to scratch '
      '(the submodule sparse checkout is intentionally not widened), '
      'using stub `vn_cs.h`/`vn_ring.h` (ids = handle values, Vulkan 1.1 '
      '+ all extensions advertised).  Result at last run: **480/480 '
      'instances byte-identical** (seeds 1 and 2, 4 instances/command).')
    A('')
    A('## Action classification (design doc 4c)')
    A('')
    A('`APU_VN_ACT[type]` is a packed `apu_vn_act_t` '
      '`{act_class[4:0], obj_kind[5:0], parent_qslot[2:0], '
      'cmdbuf_qslot[2:0], flags[7:0]}` (class in the most significant '
      'bits).  `parent_qslot` is the first LOOKUP-role q slot, '
      '`cmdbuf_qslot` the q slot holding `commandBuffer` for RECORD/'
      'CB_* commands; both use `APU_VN_QSLOT_NONE` (all-ones) when '
      'absent.  `flags[0]` = `APU_VN_ACT_F_REPLY` (GENERATE_REPLY: the '
      'command has a reply program).')
    A('')
    by_cls = {}
    for name, info in model.cmd_info.items():
        by_cls.setdefault(info['act']['class'], []).append(name)
    for cls in ACT_CLASSES:
        names = by_cls.get(cls, [])
        if not names:
            continue
        A('### %s (%d)' % (cls, len(names)))
        A('')
        for n in names:
            a = model.cmd_info[n]['act']
            A('- `%s` (kind=%d, parent_q=%s, cmdbuf_q=%s, flags=0x%02X)'
              % (n, a['obj_kind'],
                 'none' if a['parent_q'] == QSLOT_NONE else a['parent_q'],
                 'none' if a['cb_q'] == QSLOT_NONE else a['cb_q'],
                 a['flags']))
        A('')
    if 'UNSUPPORTED' in by_cls:
        A('`UNSUPPORTED` commands reach the front-end and return '
          '`VK_ERROR_FEATURE_NOT_PRESENT` (no reply program is run).')
        A('')
    # ---- §7b payload layouts (generated from the keep-lists) ----------
    PAY_DESC = {'U32': 'u32', 'U64': 'u64 (2 words)',
                'HANDLE': 'handle id (2 words)', 'PTR': 'presence (1 word)',
                'BLOB': 'data words',
                'ARRAY': 'element count (1 word)'}
    keep_cmds = [n for n, i in model.cmd_info.items()
                 if i['keep_layout']]
    if keep_cmds:
        A('## Payload layouts')
        A('')
        A('KEEP-marked ROM ops (`a[7]` in the per-command tables below) '
          'stream their words on `pay_valid_o`/`pay_data_o` in decode '
          'order; `pay_words` counts them.  Keep semantics: `U32`/`U64` '
          'emit the value words, `HANDLE` emits the two id words '
          '(unresolved), `PTR` emits the 0/1 presence word, `ARRAY` emits '
          'the element count (1 word), `BLOB` emits '
          'its data words.  This layout is generated — RTL never '
          'hand-encodes it.')
        A('')
        for name in keep_cmds:
            info = model.cmd_info[name]
            kl = info['keep_layout']
            arr_by_path = {a['path']: a for a in info['arr_info']}
            A('### %s (type %d)' % (name, info['type_id']))
            A('')
            top = [k for k in kl if k['array'] is None]
            arrs = []
            for k in kl:
                if k['array'] is not None and k['array'] not in arrs:
                    arrs.append(k['array'])
            if top:
                A('- top level: ' + ', '.join(
                    '`%s` %s' % (k['path'], PAY_DESC[k['op']])
                    for k in top))
            for ap in arrs:
                meta = arr_by_path.get(ap, {})
                items = [k for k in kl if k['array'] == ap]
                A('- per `%s` element (element count = `%s`): %s'
                  % (ap, meta.get('src', '?'), ', '.join(
                      '`%s` %s' % (k['path'], PAY_DESC[k['op']])
                      for k in items)))
            A('')
    A('## Per-command maps')
    A('')
    for name, info in model.cmd_info.items():
        prog = info['prog']
        mpc = asm['entry_of_cmd'][name]
        A('### %s — type %d, mpc %d..%d, reply %d, act %s'
          % (name, info['type_id'], mpc, mpc + len(prog) - 1,
             info['reply_id'], info['act']['class']))
        A('')
        A('| op | a | b | note |')
        A('|---|---|---|---|')
        for op, a, b, note, keep in prog:
            A('| %s | %s | 0x%X | %s%s |'
              % (op, a, b, note, ' **KEEP**' if keep else ''))
        A('')
    if unfit:
        A('## Commands that did not fit')
        A('')
        for name, why in unfit.items():
            A('- `%s`: %s' % (name, why))
        A('')
    return '\n'.join(out)


def srgb_lut():
    """§12.3 5b: sRGB u8 -> linear u16 fixed point, round-to-nearest
    of the sRGB EOTF at 1/65535 scale.  The inverse encode is a binary
    search on this monotone table (nearest entry, ties upward) — the
    same rule lands in RTL and the Python model so the two cannot
    drift."""
    tab = []
    for u in range(256):
        c = u / 255.0
        lin = c / 12.92 if c <= 0.04045 else \
            ((c + 0.055) / 1.055) ** 2.4
        tab.append(min(65535, max(0, int(lin * 65535.0 + 0.5))))
    return tab


def srgb_enc():
    """G2a: 12-bit linear (1/4095 fixed point) -> 8-bit sRGB, RNE of
    the IEC 61966-2-1 piecewise curve.  Mirrors APU_SRGB_ENC."""
    tab = []
    for u in range(4096):
        c = u / 4095.0
        s = c * 12.92 if c <= 0.0031308 else \
            1.055 * (c ** (1.0 / 2.4)) - 0.055
        tab.append(min(255, max(0, round(s * 255.0))))
    return tab


def emit_srgb(tab):
    """Write g6lc_apu_srgb_pkg.sv and tools/shader/srgb_lut.py from one
    generated table."""
    sv = []
    A = sv.append
    A('// Copyright 2026 Etienne Cimon')
    A('// SPDX-License-Identifier: CERN-OHL-S-2.0 OR '
      'LicenseRef-GSys-Commercial')
    A('// GENERATED by corev_apu/apu/tools/gen_vn_tables.py (srgb_lut).')
    A('// Do not edit — mirrors tools/shader/srgb_lut.py bit-exactly.')
    A('//')
    A('// §12.3 5b: 8-bit sRGB -> 16-bit linear (EOTF at 1/65535 fixed')
    A('// point).  The encode direction searches this monotone table')
    A('// for the nearest entry (binary search, ties upward).')
    A('//')
    A('// G2a: APU_SRGB_ENC[u12] is the ROP encode path — a 12-bit')
    A('// linear input (1/4095 fixed point) to the 8-bit sRGB code,')
    A('// RNE of the IEC 61966-2-1 curve.  The rasterizer quantizes')
    A('// the clamped f32 component to u12 and indexes this table.')
    A('package g6lc_apu_srgb_pkg;')
    A('  localparam logic [15:0] APU_SRGB_TO_LIN [0:255] = \'{')
    for i, v in enumerate(tab):
        A("    16'h%04X%s" % (v, ',' if i < 255 else ''))
    A('  };')
    A('')
    A('  localparam logic [7:0] APU_SRGB_ENC [0:4095] = \'{')
    enc = srgb_enc()
    for i in range(0, 4096, 32):
        row = ', '.join("8'h%02X" % v for v in enc[i:i + 32])
        A('    %s%s' % (row, ',' if i + 32 < 4096 else ''))
    A('  };')
    A('')
    # 7.53x smaller exact 3-tier sRGB encode LUT (544 entries vs 4096, 4096/4096 bit-identical!):
    #   Tier 0 [0..255]:     direct 256 x 8b
    #   Tier 1 [256..1023]:  96 x 12b {base[7:0], thr[3:0]} (step 8; max delta <= 1!)
    #   Tier 2 [1024..4095]: 192 x 13b {base[7:0], thr[4:0]} (step 16; max delta <= 1!)
    t1_entries = []
    for k in range(32, 128):
        blk = enc[k * 8:(k + 1) * 8]
        b0 = blk[0]
        assert blk[-1] - b0 <= 1, f'sRGB T1 span > 1 at {k*8}'
        thr = next((j for j, v in enumerate(blk) if v > b0), 8)
        t1_entries.append((b0 << 4) | thr)
    t2_entries = []
    for k in range(64, 256):
        blk = enc[k * 16:(k + 1) * 16]
        b0 = blk[0]
        assert blk[-1] - b0 <= 1, f'sRGB T2 span > 1 at {k*16}'
        thr = next((j for j, v in enumerate(blk) if v > b0), 16)
        t2_entries.append((b0 << 5) | thr)
    # Self-verify 100% bit-exact equivalence across all 4,096 inputs at generation time!
    for u in range(4096):
        if u < 256:
            got = enc[u]
        elif u < 1024:
            e1 = t1_entries[(u >> 3) - 32]
            got = (e1 >> 4) + (1 if (u & 7) >= (e1 & 0xF) else 0)
        else:
            e2 = t2_entries[(u >> 4) - 64]
            got = (e2 >> 5) + (1 if (u & 15) >= (e2 & 0x1F) else 0)
        assert got == enc[u], f'sRGB 3-tier mismatch at u={u}: {got} != {enc[u]}'
    A('  // 7.53x smaller bit-exact 3-tier sRGB encoder (544 entries vs 4096; 4096/4096 exact!)')
    A('  localparam logic [7:0] APU_SRGB_ENC_T0 [0:255] = \'{')
    for i in range(0, 256, 32):
        row = ', '.join("8'h%02X" % v for v in enc[i:i + 32])
        A('    %s%s' % (row, ',' if i + 32 < 256 else ''))
    A('  };')
    A('  localparam logic [11:0] APU_SRGB_ENC_T1 [0:95] = \'{')
    for i in range(0, 96, 16):
        row = ', '.join("12'h%03X" % v for v in t1_entries[i:i + 16])
        A('    %s%s' % (row, ',' if i + 16 < 96 else ''))
    A('  };')
    A('  localparam logic [12:0] APU_SRGB_ENC_T2 [0:191] = \'{')
    for i in range(0, 192, 16):
        row = ', '.join("13'h%04X" % v for v in t2_entries[i:i + 16])
        A('    %s%s' % (row, ',' if i + 16 < 192 else ''))
    A('  };')
    A('  function automatic logic [7:0] f_srgb_enc12(input logic [11:0] u);')
    A('    logic [11:0] e1;')
    A('    logic [12:0] e2;')
    A('    if (u[11:8] == 4\'h0)')
    A('      return APU_SRGB_ENC_T0[u[7:0]];')
    A('    else if (u[11:10] == 2\'b00) begin')
    A('      e1 = APU_SRGB_ENC_T1[u[9:3] - 7\'d32];')
    A('      return e1[11:4] + {7\'h0, ({1\'b0, u[2:0]} >= e1[3:0])};')
    A('    end else begin')
    A('      e2 = APU_SRGB_ENC_T2[u[11:4] - 8\'d64];')
    A('      return e2[12:5] + {7\'h0, ({1\'b0, u[3:0]} >= e2[4:0])};')
    A('    end')
    A('  endfunction')
    A('endpackage')
    with (REPO / 'corev_apu' / 'apu' / 'include' /
          'g6lc_apu_srgb_pkg.sv').open('w', encoding='utf-8',
                                      newline='') as f:
        f.write('\n'.join(sv) + '\n')
    py = []
    P = py.append
    P('#!/usr/bin/env python3')
    P('# Copyright 2026 Etienne Cimon')
    P('# SPDX-License-Identifier: MIT')
    P('"""GENERATED by ../gen_vn_tables.py (srgb_lut) — do not edit.')
    P('')
    P('sRGB <-> linear tables mirroring g6lc_apu_srgb_pkg.sv')
    P('bit-exactly: TO_LIN16[u8] is the hardware decode LUT;')
    P('lin16_to_srgb8 is the binary-search encode; lin12_to_srgb8 is')
    P('the ROP encode LUT (RNE of the IEC 61966-2-1 curve)."""')
    P('')
    P('TO_LIN16 = (')
    for i in range(0, 256, 8):
        P('    ' + ', '.join('0x%04X' % v for v in tab[i:i + 8]) + ',')
    P(')')
    P('')
    enc = srgb_enc()
    P('ENC12 = (')
    for i in range(0, 4096, 16):
        P('    ' + ', '.join('0x%02X' % v for v in enc[i:i + 16]) + ',')
    P(')')
    P('')
    P('')
    P('def srgb8_to_lin16(u):')
    P('    return TO_LIN16[u & 0xFF]')
    P('')
    P('')
    P('def lin16_to_srgb8(x):')
    P('    """binary search: nearest table entry, ties upward — the')
    P('    same rule the RTL encode path implements."""')
    P('    lo, hi = 0, 255')
    P('    while lo < hi:')
    P('        mid = (lo + hi + 1) >> 1')
    P('        if TO_LIN16[mid] <= x:')
    P('            lo = mid')
    P('        else:')
    P('            hi = mid - 1')
    P('    if lo < 255 and TO_LIN16[lo + 1] - x <= x - TO_LIN16[lo]:')
    P('        lo += 1')
    P('    return lo')
    P('')
    P('')
    P('def lin12_to_srgb8(u):')
    P('    """G2a: 12-bit linear (1/4095) -> 8-bit sRGB via the same')
    P('    APU_SRGB_ENC table the rasterizer indexes."""')
    P('    return ENC12[u & 0xFFF]')
    with (TOOLS / 'shader' / 'srgb_lut.py').open(
            'w', encoding='utf-8', newline='') as f:
        f.write('\n'.join(py) + '\n')


def emit_imgfmts(model):
    """Write tools/shader/img_fmts.py — the device image-format table
    (names, vk2dfmt, bpp, attr) mirroring APU_VN_IMG_FMT/IMG_BPP/
    IMG_ATTR in g6lc_apu_vn_pkg.sv so spirv_model cannot drift."""
    names, vk2d, bpp, attr = model.img_fmt_tables()
    py = []
    P = py.append
    P('#!/usr/bin/env python3')
    P('# Copyright 2026 Etienne Cimon')
    P('# SPDX-License-Identifier: MIT')
    P('"""GENERATED by ../gen_vn_tables.py (img_fmts) — do not edit.')
    P('')
    P('Device image-format ids mirroring APU_VN_IMG_FMT/IMG_BPP/')
    P('IMG_ATTR in include/g6lc_apu_vn_pkg.sv.  ATTR packs')
    P('{comps-1[2:0], uint[3], flt[4], half[5], bgr[6], srgb[7]}."""')
    P('')
    P('NAMES = (')
    for n in names:
        P('    %r,' % n)
    P(')')
    P('')
    P('VK2D = (')
    for i in range(0, 256, 16):
        P('    ' + ', '.join('%d' % v for v in vk2d[i:i + 16]) + ',')
    P(')')
    P('')
    P('BPP = %r' % (tuple(bpp),))
    P('')
    P('ATTR = %r' % (tuple(attr),))
    with (TOOLS / 'shader' / 'img_fmts.py').open(
            'w', encoding='utf-8', newline='') as f:
        f.write('\n'.join(py) + '\n')


_LIMITS_MEMBERS = None


def limits_member_names():
    """VkPhysicalDeviceLimits member names from the pinned vk.xml registry.

    profile_words() emits ``lim.get(v.name, 0)`` for every struct member, so
    a member absent from vn_device_profile.toml silently reports 0 to the
    guest. The audit requires every member to be declared explicitly.
    """
    global _LIMITS_MEMBERS
    if _LIMITS_MEMBERS is None:
        reg = vkxml.VkRegistry.parse(
            VN_DIR / 'xmls' / 'vk.xml',
            [VN_DIR / 'xmls' / 'VK_EXT_command_serialization.xml',
             VN_DIR / 'xmls' / 'VK_MESA_venus_protocol.xml'])
        _LIMITS_MEMBERS = {v.name for v in
                           reg.type_table['VkPhysicalDeviceLimits'].variables}
    return _LIMITS_MEMBERS


def audit_profile(profile, *, waves=32):
    findings = []
    checked = 0

    def check(rule, actual, expected, valid):
        nonlocal checked
        checked += 1
        if not valid:
            findings.append({'rule': rule, 'actual': actual, 'required': expected})

    version_text = profile.get('device', {}).get('apiVersion', '')
    version = re.fullmatch(r'1\.([0-4])\.\d+', str(version_text))
    check('device.apiVersion', version_text, 'an explicit Vulkan 1.0–1.4 version', bool(version))
    minor = int(version[1]) if version else 0
    limits = profile.get('limits', {})
    lanes = profile.get('subgroup', {}).get('subgroupSize')
    check('subgroup.subgroupSize', lanes, '4 or 8 physical lanes',
          type(lanes) is int and lanes in (4, 8))
    check('shader.maxWaves', waves, '8, 16, 32 or 64',
          type(waves) is int and waves in (8, 16, 32, 64))
    if type(lanes) is int and type(waves) is int:
        cap = min(256, lanes * waves)
        n = limits.get('maxComputeWorkGroupInvocations')
        check('limits.residentInvocations', n, f'1..{cap}', type(n) is int and 1 <= n <= cap)
        dims = limits.get('maxComputeWorkGroupSize')
        check('limits.implementedShape', dims, f'up to [{cap}, {cap}, {min(64, cap)}]',
              isinstance(dims, list) and len(dims) == 3 and
              all(type(x) is int and 1 <= x <= bound
                  for x, bound in zip(dims, (cap, cap, min(cap, 64)))))
    check('limits.implementedGrid', limits.get('maxComputeWorkGroupCount'),
          '[65535, 65535, 65535]', limits.get('maxComputeWorkGroupCount') == [65535] * 3)
    minima = {'maxBoundDescriptorSets': 4, 'maxPushConstantsSize': 128,
              'maxPerStageResources': 128, 'maxDescriptorSetUniformBuffers': 72,
              'maxDescriptorSetStorageBuffers': 24, 'maxDescriptorSetStorageImages': 24,
              'maxComputeWorkGroupInvocations': 128, 'maxImageDimension2D': 4096,
              'maxImageArrayLayers': 256, 'subTexelPrecisionBits': 4,
              'mipmapPrecisionBits': 4}
    if minor >= 4:
        minima.update(maxBoundDescriptorSets=7, maxPushConstantsSize=256,
                      maxPerStageResources=200, maxDescriptorSetUniformBuffers=90,
                      maxDescriptorSetStorageBuffers=96, maxDescriptorSetStorageImages=144,
                      maxComputeWorkGroupInvocations=256, maxImageDimension2D=8192,
                      maxImageArrayLayers=2048, subTexelPrecisionBits=8, mipmapPrecisionBits=6)
    for name, minimum in minima.items():
        value = limits.get(name, 0)
        check('limits.' + name, value, f'>= {minimum}', type(value) is int and value >= minimum)
    # Every VkPhysicalDeviceLimits member must be declared: profile_words()
    # zero-defaults the undeclared ones, so absence is indistinguishable
    # from an explicit 0 downstream.
    members = limits_member_names()
    declared = set(limits)
    check('limits.declaredMembers', sorted(members - declared),
          'every VkPhysicalDeviceLimits member declared',
          members <= declared)
    check('limits.unknownMembers', sorted(declared - members),
          'no limit names outside VkPhysicalDeviceLimits',
          declared <= members)
    # Vulkan required-minimum floors that are not plain ">= int" checks.
    mio = limits.get('minInterpolationOffset', 0)
    check('limits.minInterpolationOffset', mio, '<= -0.5',
          isinstance(mio, (int, float)) and mio <= -0.5)
    mxio = limits.get('maxInterpolationOffset', 0)
    check('limits.maxInterpolationOffset', mxio, '>= 0.5',
          isinstance(mxio, (int, float)) and mxio >= 0.5)
    spib = limits.get('subPixelInterpolationOffsetBits', 0)
    check('limits.subPixelInterpolationOffsetBits', spib, '>= 4',
          type(spib) is int and spib >= 4)
    vpsb = limits.get('viewportSubPixelBits', 0)
    check('limits.viewportSubPixelBits', vpsb, '>= 4',
          type(vpsb) is int and vpsb >= 4)
    dfsa = limits.get('maxFragmentDualSrcAttachments', 0)
    check('limits.maxFragmentDualSrcAttachments', dfsa, '>= 1',
          type(dfsa) is int and dfsa >= 1)
    for name in ('optimalBufferCopyOffsetAlignment',
                 'optimalBufferCopyRowPitchAlignment'):
        value = limits.get(name, 0)
        check('limits.' + name, value, 'power of two >= 1',
              type(value) is int and value >= 1 and (value & (value - 1)) == 0)
    shape = limits.get('maxComputeWorkGroupSize', [])
    minimum_shape = [256, 256, 64] if minor >= 4 else [128, 128, 64]
    check('limits.maxComputeWorkGroupSize', shape, minimum_shape,
          isinstance(shape, list) and len(shape) == 3 and
          all(type(v) is int and v >= minimum for v, minimum in zip(shape, minimum_shape)))
    queue = profile.get('queue_family0', {})
    flags = set(str(queue.get('queueFlags', '')).split('|'))
    if minor >= 4 and flags & {'GRAPHICS', 'COMPUTE'}:
        check('queue_family0.queueFlags', sorted(flags), 'TRANSFER for graphics/compute queues',
              'TRANSFER' in flags)
    timestamps = queue.get('timestampValidBits', 0)
    check('queue_family0.timestampValidBits', timestamps, '0 or 36..64',
          type(timestamps) is int and (timestamps == 0 or 36 <= timestamps <= 64))
    if timestamps:
        period = limits.get('timestampPeriod', 0)
        check('limits.timestampPeriod', period, 'finite positive nanoseconds per tick',
              type(period) in (int, float) and 0 < period < float('inf'))
    # A single vkAllocateMemory is backed by exactly one heap (type-0 eager
    # in heap0, lazy type-1 ALLOC_HI in heap1), so the advertised maximum
    # allocation must not exceed the larger heap span.
    mem = profile.get('memory', {})
    heaps = [int(mem.get(k, 0)) for k in ('heap0_size', 'heap1_size')]
    heaps = [h for h in heaps if h > 0]
    heap_max = max(heaps) if heaps else 0
    m3sz = int(profile.get('maintenance3', {}).get('maxMemoryAllocationSize', 0))
    check('maintenance3.maxMemoryAllocationSize', m3sz,
          'power of two, <= max(heap0_size, heap1_size)',
          m3sz >= 1 and (m3sz & (m3sz - 1)) == 0 and
          heap_max > 0 and m3sz <= heap_max)
    # Buffers and images are backed by a single heap-backed allocation
    # (no sparse binding), so their advertised size caps share the bound.
    vp = profile.get('properties', {})
    mbuf = int(vp.get('maxBufferSize', 0))
    check('properties.maxBufferSize', mbuf, '<= max(heap0_size, heap1_size)',
          mbuf >= 1 and heap_max > 0 and mbuf <= heap_max)
    ip = profile.get('image_format_props', {})
    mres = int(ip.get('maxResourceSize', 0))
    check('image_format_props.maxResourceSize', mres,
          '<= max(heap0_size, heap1_size)',
          mres >= 1 and heap_max > 0 and mres <= heap_max)
    image_only = {'SAMPLED_IMAGE', 'STORAGE_IMAGE', 'STORAGE_IMAGE_ATOMIC',
                  'COLOR_ATTACHMENT', 'COLOR_ATTACHMENT_BLEND', 'DEPTH_STENCIL_ATTACHMENT',
                  'BLIT_SRC', 'BLIT_DST', 'SAMPLED_IMAGE_FILTER_LINEAR', 'TRANSFER_SRC', 'TRANSFER_DST'}
    for name, entry in profile.get('formats', {}).items():
        # G1c: fmt3's buffer column is the entry's fb string; image
        # features live in f and no longer alias into bufferFeatures
        bits = set(str(entry.get('fb', '')).split('|'))
        invalid = sorted(bits & image_only)
        check(f'formats.{name}.bufferFeatures', invalid,
              'no image-only bits in fmt3 buffer column', not invalid)
    if minor >= 4:
        required = ('fullDrawIndexUint32', 'imageCubeArray', 'independentBlend', 'sampleRateShading',
                    'drawIndirectFirstInstance', 'depthClamp', 'depthBiasClamp', 'samplerAnisotropy',
                    'fragmentStoresAndAtomics', 'shaderStorageImageExtendedFormats',
                    'shaderUniformBufferArrayDynamicIndexing', 'shaderSampledImageArrayDynamicIndexing',
                    'shaderStorageBufferArrayDynamicIndexing', 'shaderStorageImageArrayDynamicIndexing',
                    'shaderImageGatherExtended', 'shaderInt16', 'largePoints', 'samplerYcbcrConversion',
                    'storageBuffer16BitAccess', 'variablePointers', 'variablePointersStorageBuffer',
                    'samplerMirrorClampToEdge', 'scalarBlockLayout',
                    'shaderUniformTexelBufferArrayDynamicIndexing', 'shaderStorageTexelBufferArrayDynamicIndexing',
                    'shaderInt8', 'storageBuffer8BitAccess')
        features = profile.get('features', {})
        for name in required:
            value = features.get(name, False)
            check('features.' + name, value, True, value is True)
        operations = set(str(profile.get('subgroup', {}).get('supportedOperations', '')).split('|'))
        check('subgroup.supportedOperations', sorted(operations), 'CLUSTERED|ROTATE_CLUSTERED',
              {'CLUSTERED', 'ROTATE_CLUSTERED'} <= operations)
    return {'schemaVersion': 1, 'status': 'fail' if findings else 'pass', 'conformance': False,
            'scope': 'bounded static profile audit; execution semantics, complete limits and CTS not checked',
            'normativeSource': 'https://docs.vulkan.org/refpages/latest/refpages/source/VK_VERSION_1_4.html',
            'apiVersion': version_text, 'checkedRules': checked, 'findings': findings}


SKU_PRESETS = {
    'fpga128m':  dict(mem_mib=128,   guest_mib=64,   priv_mib=32,   cores=1,  lanes=8,  rast=1, waves=16, alu64=4, sfu=4, schans=1, sticks=1, mhz=1000),
    'emb512m':   dict(mem_mib=512,   guest_mib=256,  priv_mib=192,  cores=2,  lanes=8,  rast=1, waves=16, alu64=4, sfu=4, schans=2, sticks=1, mhz=1000),
    'x11_2g':    dict(mem_mib=2048,  guest_mib=1024, priv_mib=768,  cores=4,  lanes=16, rast=2, waves=32, alu64=4, sfu=4, schans=4, sticks=2, mhz=1000),
    'desktop4g': dict(mem_mib=4096,  guest_mib=2048, priv_mib=1536, cores=8,  lanes=16, rast=4, waves=32, alu64=2, sfu=4, schans=8, sticks=2, mhz=1000),
    'cs2_4g':    dict(mem_mib=4096,  guest_mib=2048, priv_mib=1536, cores=8,  lanes=16, rast=4, waves=32, alu64=2, sfu=4, schans=8, sticks=2, mhz=1000),
    'max16g':    dict(mem_mib=16384, guest_mib=8192, priv_mib=6144, cores=16, lanes=32, rast=4, waves=64, alu64=2, sfu=2, schans=8, sticks=4, mhz=1000),
}


def apply_sku_cfg(profile, sku_name=None, mem_mib=None, cores=None, lanes=None, rast=None, schans=None, mhz=None, waves=None):
    """Apply configurable memory (MB/GB), Storamic channels, and pipeline counts
    onto profile dict and return analytical throughput/FLOPs-per-area/Roofline summary."""
    cfg = dict(SKU_PRESETS[sku_name]) if sku_name else dict(SKU_PRESETS['fpga128m'])
    if sku_name is None:
        cfg['lanes'] = profile.get('subgroup', {}).get('subgroupSize', 8)
        cfg['waves'] = 32
    if mem_mib is not None:
        cfg['mem_mib']   = int(mem_mib)
        cfg['guest_mib'] = max(32, int(mem_mib) // 2)
        cfg['priv_mib']  = max(16, (int(mem_mib) * 3) // 8)
    if cores  is not None: cfg['cores']  = int(cores)
    if lanes  is not None: cfg['lanes']  = int(lanes)
    if rast   is not None: cfg['rast']   = int(rast)
    if schans is not None: cfg['schans'] = int(schans)
    if mhz    is not None: cfg['mhz']    = int(mhz)
    if waves  is not None: cfg['waves']  = int(waves)
    if any(x is not None for x in (sku_name, mem_mib, cores, lanes, rast, schans, mhz, waves)):
        if sku_name is not None or mem_mib is not None:
            priv_b  = cfg['priv_mib']  << 20
            guest_b = cfg['guest_mib'] << 20
            profile.setdefault('memory', {})
            profile['memory']['heap0_size'] = priv_b
            profile['memory']['heap1_size'] = guest_b
            profile.setdefault('maintenance3', {})
            profile['maintenance3']['maxMemoryAllocationSize'] = max(priv_b, guest_b)
            profile.setdefault('image_format_props', {})
            profile['image_format_props']['maxResourceSize'] = min(max(priv_b, guest_b), 0x40000000)
        profile.setdefault('subgroup', {})
        profile['subgroup']['subgroupSize'] = cfg['lanes']
        profile.setdefault('limits', {})
        max_inv = min(256, cfg['lanes'] * cfg['waves'])
        profile['limits']['maxComputeWorkGroupInvocations'] = max_inv
        profile['limits']['maxComputeWorkGroupSize'] = [max_inv, max_inv, min(max_inv, 64)]
        if sku_name is not None or mhz is not None:
            profile['limits']['timestampPeriod'] = round(1000.0 / cfg['mhz'], 4)
    fp32_fpc = 2 * cfg['cores'] * cfg['lanes'] * 4
    fp32_gf  = (fp32_fpc * cfg['mhz']) / 1000.0
    fp16_gf  = 2.0 * fp32_gf
    fp64_gf  = ((2 * cfg['cores'] * cfg['lanes']) * cfg['mhz']) / (1000.0 * cfg['alu64'])
    bw_gbs   = (cfg['schans'] * 8 * cfg['mhz']) / 1000.0
    ridge    = round(fp32_gf / bw_gbs, 1) if bw_gbs else 0.0
    kge      = (180 + cfg['cores'] * cfg['lanes'] * 4 * 18
                + (cfg['cores'] * cfg['lanes'] * 52) // cfg['alu64']
                + (cfg['cores'] * cfg['lanes'] * 24) // cfg['sfu']
                + cfg['cores'] * (160 + cfg['waves'] * 4) + cfg['rast'] * 140
                + cfg['schans'] * 32)
    return dict(cfg=cfg, fp32_flops_per_cyc=fp32_fpc, fp32_gflops=fp32_gf,
                fp16_gflops=fp16_gf, fp64_gflops=fp64_gf, storamic_bw_gbs=bw_gbs,
                roofline_ridge_flop_per_byte=ridge, est_kge=kge,
                gflops_per_mge=round((fp32_gf * 1000.0) / kge, 1))


def main():
    parser = argparse.ArgumentParser(description='Generate Venus tables or audit the profile without writing outputs.')
    parser.add_argument('--audit-profile', action='store_true')
    parser.add_argument('--profile', type=Path)
    parser.add_argument('--sku', choices=sorted(SKU_PRESETS), default=None,
                        help='Apply named scalability SKU preset (memory MB/GB + pipelines + Storamic channels)')
    parser.add_argument('--mem-mib', type=int, default=None, help='Total APU memory in MiB (128..16384)')
    parser.add_argument('--shader-cores', type=int, default=None, help='Parallel shader pipelines (1..16)')
    parser.add_argument('--shader-lanes', type=int, choices=(4, 8), default=None,
                        help='Physical SIMT lanes / subgroupSize (4/8)')
    parser.add_argument('--max-waves', type=int, choices=(8, 16, 32, 64), default=None,
                        help='Resident waves per shader core')
    parser.add_argument('--rast-pipes', type=int, default=None, help='Parallel raster pipelines (1/2/4)')
    parser.add_argument('--storamic-chans', type=int, default=None, help='Storamic memory channels (1/2/4/8)')
    parser.add_argument('--clock-mhz', type=int, default=None, help='Target clock frequency in MHz')
    parser.add_argument('--print-skus', action='store_true', help='Print Pareto FLOPs/area & Storamic Roofline table for all SKUs and exit')
    args = parser.parse_args()
    if args.print_skus:
        print('# Analytical SKU projections (lanes>8 or sub-256 residency are not implementable Venus geometries)')
        for name in ('fpga128m', 'emb512m', 'x11_2g', 'desktop4g', 'max16g'):
            m = apply_sku_cfg({}, sku_name=name)
            c = m['cfg']
            print(f"{name:10s} mem={c['mem_mib']:5d}MiB cores={c['cores']:2d}x{c['lanes']:2d}L rast={c['rast']} "
                  f"st={c['schans']}ch/{c['sticks']}stk BW={m['storamic_bw_gbs']:4.0f}GB/s ridge={m['roofline_ridge_flop_per_byte']:4.1f}F/B "
                  f"FP32={m['fp32_gflops']:7.1f}GF FP16={m['fp16_gflops']:7.1f}GF FP64={m['fp64_gflops']:5.1f}GF "
                  f"area~{m['est_kge']:5d}kGE eff={m['gflops_per_mge']:5.1f}GF/MGE")
        return 0
    if args.profile and not args.audit_profile:
        parser.error('--profile is supported only with --audit-profile')
    profile_path = args.profile or TOOLS / 'vn_device_profile.toml'
    profile = tomllib.loads(profile_path.read_text(encoding='utf-8'))
    sku_info = apply_sku_cfg(profile, args.sku, args.mem_mib, args.shader_cores,
                             args.shader_lanes, args.rast_pipes, args.storamic_chans,
                             args.clock_mhz, waves=args.max_waves)
    result = audit_profile(profile, waves=sku_info['cfg']['waves'])
    if args.audit_profile:
        result['skuMetrics'] = sku_info
        print(json.dumps(result, indent=2))
        return 1 if result['findings'] else 0
    if result['findings']:
        parser.error('unsupported Venus profile: ' + ', '.join(f['rule'] for f in result['findings']))
    model = Model(profile)
    names = model.read_command_set(TOOLS / 'vn_command_set.txt')
    unfit = model.run(names)
    asm = model.assemble()
    emit_srgb(srgb_lut())
    emit_imgfmts(model)
    # fix PNEXT/RPTR table operands now that offsets are known
    # (chain tbl indices were stored as list indices; recompute word offsets)
    sv = emit_sv(model, asm, profile)
    out = REPO / 'corev_apu' / 'apu' / 'include' / 'g6lc_apu_vn_pkg.sv'
    # newline='' keeps LF on every host: the generated file is compared
    # byte-for-byte against the remote harness checkout.
    with out.open('w', encoding='utf-8', newline='') as f:
        f.write(sv)
    md = emit_md(model, asm, unfit)
    with (TOOLS / 'g6lc_apu_vn_tables.md').open(
            'w', encoding='utf-8', newline='') as f:
        f.write(md)
    print('commands: %d, unfit: %d' % (len(model.cmd_progs), len(unfit)))
    for n, why in unfit.items():
        print('  UNFIT %s: %s' % (n, why))
    print('dec ROM %d words, reply ROM %d words, chain %d words, '
          'const %d, profile %d' %
          (len(asm['dec']), len(asm['rep']), len(asm['chain']),
           len(model.consts), len(model.profile_words_pool)))


if __name__ == '__main__':
    sys.exit(main())
