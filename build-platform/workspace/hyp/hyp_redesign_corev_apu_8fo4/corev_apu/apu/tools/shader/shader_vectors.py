#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Increment-4a ShaderCore vector generator (architecture doc 7a/10).

For every corpus shader x every seeded input set this emits
`verif/tb/apu/sh_vectors/<name>_<seed>.{hex,exp}` plus per-shader
`.tab` files (spirv_scan.py's table image), a mutated-module case
(`<name>_mut0`) and an unsupported-opcode case (`<name>_bad0`).

.hex (input, $readmemh, one word per line):
  [0] n_spv_words      [1] n_bindings      [2] n_push_words
  [3] gx               [4] gy              [5] gz
  [6] flags  (bit0: module is expected to commit-fault; bit1: mutated
              module -- outputs must DIFFER from the unmutated .exp)
  [7] case tag (free)
  [8..] spv words
  then per binding: {set, binding, size_bytes, mem_addr, aux}
       (5 words; aux bit24 = image/sampler bind — then 5 meta words
        follow carrying the record's bytes 10..27:
        {h[31:16],w[15:0]}, {layers[31:16],mdim[15:8],fmt[7:0]},
        swizzle[11:0], sampler word0, sampler word1)
  then n_push_words push words
  then the dynamic-offset section: n entries {set, ordinal, offset}
  then per binding in order: size_bytes/4 init words (image binds:
       device layout — layer-major, per-mip 64B-aligned pitch)
  sentinel: FFFFFFFF FFFFFFFF

.exp (expected, $readmemh):
  [0] expect_commit_fault  (fault code, 0 = commits)
  [1] expect_fault_opcode  (offending opcode, 0 none)
  [2] expect_robust        (MODEL robustness fault count — the
                            spirv_model.py prediction; Gate 1
                            requires the RTL to match bit-exact)
  [3] expect_done          (0 no work_done, 1 ok, 2 fault)
  [4] n_bindings
  then per binding: {binding, size_bytes, mem_addr, is_out}
  then ORACLE section: per is_out binding, size/4 lavapipe words
  then MODEL section:  per is_out binding, size/4 spirv_model words
  then CLASS section:  per is_out binding, size/4 class words
                       (0 = integer/bool → Gate 2 bit-exact,
                        1 = float → Gate 2 <= 2 ULP,
                        2 = unorm-sampled float → |d| <= 0.005,
                        3 = packed unorm byte lanes → +-1 per byte,
                        4|(op<<8) = sfu op index (xnum-13) → bound
                        from g6lc_apu_sfu_pkg.APU_SFU_BND_*)
  sentinel: FFFFFFFF FFFFFFFF
  Commit-fault cases carry no oracle/model/class sections.

Buffer address map: binding i gets base ADDR0 + i*0x1000.
"""
import json
import os
import random
import re
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
CORPUS = os.path.join(HERE, 'corpus')
OUT = os.path.abspath(os.path.join(HERE, '..', '..', '..', '..', 'verif',
                                   'tb', 'apu', 'sh_vectors'))
ADDR0 = 0x8000
SENT = [0xFFFFFFFF, 0xFFFFFFFF]

sys.path.insert(0, HERE)
sys.path.insert(0, os.path.dirname(HERE))   # tools/ — vn_specialization
import img_fmts  # noqa: E402
import bc_dec   # noqa: E402  NR6 — mirrors g6lc_apu_bc_dec
from vn_specialization import specialize  # noqa: E402

# ---- §12.3 C/5b image binds -------------------------------------------
def img_mdim(v, m):
    return max(v >> m, 1)


def img_words(spec):
    """device layout byte size in u32 words (layer-major, per-mip
    64B-aligned pitch) — mirrors vnfront/vn_golden img_layer_bytes."""
    fmt = spec['fmt'] & 63
    bpp = img_fmts.BPP[fmt]
    isbc = bc_dec.is_bc(fmt)
    wm, hm, acc = spec['w'], spec['h'], 0
    for _m in range(spec.get('mips', 1)):
        wd, hd = img_mdim(wm, 0), img_mdim(hm, 0)
        # NR6/BC: pitch spans the 4x4 block columns, plane the block
        # rows — matching shwave's W_TXM block walk and vnfront's
        # img_layer_bytes.
        aw = ((wd + 3) >> 2) if isbc else wd
        ah = ((hd + 3) >> 2) if isbc else hd
        acc += ((aw * bpp + 63) & ~63) * ah
        wm, hm = wd >> 1, hd >> 1
    return acc * spec.get('layers', 1) // 4


def smp_words(s):
    """sampler params -> the record's {w0,w1} (vnfront StSamCk)."""
    s = s or {}
    def q44(x):
        return max(0, min(255, int(round(float(x) * 16))))
    w0 = (s.get('mag', 0) | s.get('min', 0) << 2 | s.get('mm', 0) << 4 |
          s.get('au', 0) << 5 | s.get('av', 0) << 8 |
          s.get('aw', 0) << 11 | s.get('bc', 0) << 14 |
          s.get('cmo', 0) << 17 | s.get('cen', 0) << 20 |
          s.get('unn', 0) << 21)
    w1 = (q44(s.get('minl', 0.0)) | q44(s.get('maxl', 0.0)) << 8 |
          ((q44(abs(s.get('bias', 0.0))) |
            (0x100 if s.get('bias', 0.0) < 0 else 0)) << 16))
    return w0, w1


def img_spec(spec, seed):
    return spec(seed) if callable(spec) else spec


def img_meta(spec, seed):
    """the 5 record-meta words trailing an image bind entry."""
    sp = img_spec(spec, seed)
    s0, s1 = smp_words(sp.get('smp'))
    mdim = ((sp.get('dim', 0) & 3) << 4) | (sp.get('mips', 1) & 0xF)
    return [sp['w'] | sp['h'] << 16,
            sp['fmt'] | mdim << 8 | sp.get('layers', 1) << 16,
            sp.get('swz', 0), s0, s1]


def img_bind(st, bd, spec, kind, out=0, idx=0, smp=None):
    """image binding tuple; spec may be dict or seed->dict (then smp
    is folded in per seed)."""
    if callable(spec) or smp is not None:
        def full(s, _spec=spec, _smp=smp):
            sp = dict(_spec(s) if callable(_spec) else _spec)
            extra = _smp(s) if callable(_smp) else _smp
            if extra:
                sp['smp'] = extra
            return sp
        spec = full
    size = img_words(img_spec(spec, 1))
    return (st, bd, size, out, (kind << 16) | idx | (1 << 24), spec)


def _bc1_sub(c0, c1):
    """8-byte BC1 block: RGB565 endpoints c0/c1 + a 2-bit index field
    cycling all four palette entries so interpolation is exercised."""
    idx = 0
    for p in range(16):
        idx |= ((p * 5 + 1) & 3) << (p * 2)
    return [c0 & 0xFF, (c0 >> 8) & 0xFF, c1 & 0xFF, (c1 >> 8) & 0xFF,
            idx & 0xFF, (idx >> 8) & 0xFF, (idx >> 16) & 0xFF,
            (idx >> 24) & 0xFF]


def _bc4_sub(a0, a1):
    """8-byte BC4 block: u8 endpoints + a 3-bit index field cycling all
    eight weights."""
    idx = 0
    for p in range(16):
        idx |= ((p * 3 + 1) & 7) << (p * 3)
    return [a0 & 0xFF, a1 & 0xFF] + \
        [(idx >> (8 * i)) & 0xFF for i in range(6)]


def _bc_fill(fmt, bpp, bx, by_, m, ly, seed):
    """deterministic BC block bytes for device fmt — endpoints/weights
    vary per block and the index fields hit every palette entry, so
    BC1 interpolation, BC1 3-colour+alpha, and the BC4 6/8-alpha modes
    are all exercised.  Unused high bytes stay zero (8-byte blocks)."""
    codec = bc_dec.BC_CODEC[fmt & 0x3F]
    h = (seed * 0x9E3779B1) ^ (fmt * 0x85EBCA6B) ^ (bx * 0xC2B2AE35) ^ \
        (by_ * 0x27D4EB2F) ^ (m * 0x165667B1) ^ (ly * 0xD3A2646C)
    # saturated, position-varying RGB565 endpoints
    c0 = (((bx * 37 + by_ * 11 + m * 5 + ly * 3 + (h & 0xFF)) & 0x1F)
          << 11) | (((by_ * 29 + m * 7 + (h >> 8)) & 0x3F) << 5) | \
         ((bx * 13 + ly * 17 + m + (h >> 16)) & 0x1F)
    c1 = (((by_ * 41 + bx * 7 + m * 3 + (h >> 20)) & 0x1F) << 11) | \
         (((bx * 19 + m * 11 + (h >> 24)) & 0x3F) << 5) | \
         ((by_ * 23 + ly * 5 + (h >> 28)) & 0x1F)
    a0 = (h >> 4) & 0xFF
    a1 = (h >> 12) & 0xFF
    blk = [0] * 16
    if codec in (0, 1):                          # BC1 (8 bytes)
        blk[:8] = _bc1_sub(c0, c1)
    elif codec == 2:                             # BC2: nibble alpha + BC1
        blk[:8] = [(0xA5 if (h >> i) & 1 else 0x5A) for i in range(8)]
        blk[8:] = _bc1_sub(c0, c1)
    elif codec == 3:                             # BC3: BC4 alpha + BC1
        blk[:8] = _bc4_sub(a0, a1)
        blk[8:] = _bc1_sub(c0, c1)
    elif codec in (4, 5):                        # BC4 (8 bytes)
        blk[:8] = _bc4_sub(a0, a1)
    elif codec in (6, 7):                        # BC5: 2x BC4 (16 bytes)
        blk[:8] = _bc4_sub(a0, a1)
        blk[8:] = _bc4_sub((h >> 20) & 0xFF, (h >> 28) & 0xFF)
    elif codec in (8, 9):                        # BC6H mode 3 (16 bytes)
        # M[4:0]=3, six 10-bit endpoints at b[5:64], 4-bit indices at
        # b[65..127] (anchor texel stores 3 bits, IB^3 implicit).
        # Endpoint fields span a moderate band so unquantize lands on
        # finite fp16; signed (codec 9) fields use the full 10-bit
        # range so both positive and negative endpoints appear.
        blk128 = 3
        if codec == 8:
            eps = [(0x100 + ((h >> (i * 3)) & 0xFF) * 2 + bx + by_ + m +
                    ly + i * 37) & 0x3FF for i in range(6)]
        else:
            eps = [((h >> (i * 4)) ^ (bx * 13 + by_ * 7 + m * 3 +
                    ly * 5 + i * 97)) & 0x3FF for i in range(6)]
        for val, lo in zip(eps, (5, 15, 25, 35, 45, 55)):
            blk128 |= (val & 0x3FF) << lo
        for p in range(16):
            idx = ((h >> (p * 3)) ^ (p * 5) ^ (bx + by_ + m + ly)) & 0xF
            if p == 0:
                blk128 |= (idx & 7) << 65
            else:
                blk128 |= (idx & 0xF) << (64 + p * 4)
        blk = [(blk128 >> (8 * i)) & 0xFF for i in range(16)]
    elif codec == 10:                            # BC7 mode 6 (16 bytes)
        # b[6:0]=0x40 -> mode 6: RGBAP 7.7.7.7.1, one subset, P-bit per
        # endpoint (E0->b63, E1->b64) shared across its RGBA channels.
        blk128 = 1 << 6
        # 7-bit endpoint fields at lo = 7,14,21,28,35,42,49,56 (R0,R1,
        # G0,G1,B0,B1,A0,A1).  Channel value = (field<<1)|P.
        p0 = (h >> 8) & 1
        p1 = (h >> 9) & 1
        fld = [(0x10 + ((h >> (i * 4)) & 0x3F) * 2 + bx + by_ + m + ly)
               & 0x7F for i in range(8)]
        for val, lo in zip(fld, (7, 14, 21, 28, 35, 42, 49, 56)):
            blk128 |= (val & 0x7F) << lo
        blk128 |= p0 << 63
        blk128 |= p1 << 64
        for p in range(16):
            idx = ((h >> (p * 2)) ^ (p * 7) ^ (bx * 3 + by_ + m * 5 + ly)) \
                & 0xF
            if p == 0:
                blk128 |= (idx & 7) << 65
            else:
                blk128 |= (idx & 0xF) << (64 + p * 4)
        blk = [(blk128 >> (8 * i)) & 0xFF for i in range(16)]
    else:                                        # fallback: raw fill
        r = random.Random(h & 0xFFFFFFFF)
        blk = [r.getrandbits(8) for _ in range(bpp)] + [0] * (16 - bpp)
    return blk[:bpp]


def img_init(spec, seed):
    """init words in device layout (layer-major, 64B-aligned rows)."""
    rng = random.Random(seed * 7919 + spec['w'] + spec['fmt'] * 131)
    fmt = spec['fmt'] & 63
    bpp = img_fmts.BPP[fmt]
    attr = img_fmts.ATTR[fmt]
    isbc = bc_dec.is_bc(fmt)
    isint = (attr >> 3) & 1
    ish16 = (attr >> 5) & 1
    isflt = ((attr >> 4) | ish16) & 1
    buf = bytearray(img_words(spec) * 4)
    wm, hm = spec['w'], spec['h']
    mofs = []
    acc = 0
    for _m in range(spec.get('mips', 1)):
        wd, hd = img_mdim(wm, 0), img_mdim(hm, 0)
        # NR6/BC: pitch spans block columns, plane height block rows.
        aw = ((wd + 3) >> 2) if isbc else wd
        ah = ((hd + 3) >> 2) if isbc else hd
        pit = (aw * bpp + 63) & ~63
        mofs.append((acc, pit, wd, hd))
        acc += pit * ah
        wm, hm = wd >> 1, hd >> 1
    layb = acc
    if isbc:
        for ly in range(spec.get('layers', 1)):
            for m, (mo, pit, wd, hd) in enumerate(mofs):
                aw = (wd + 3) >> 2
                ah = (hd + 3) >> 2
                for by_ in range(ah):
                    for bx in range(aw):
                        off = ly * layb + mo + by_ * pit + bx * bpp
                        for i, byte in enumerate(
                                _bc_fill(fmt, bpp, bx, by_, m, ly, seed)):
                            buf[off + i] = byte
    else:
        for ly in range(spec.get('layers', 1)):
            for m, (mo, pit, wd, hd) in enumerate(mofs):
                for y in range(hd):
                    for x in range(wd):
                        off = ly * layb + mo + y * pit + x * bpp
                        if isint:
                            for c in range(bpp // 4):
                                v = (x * 1009 + y * 101 + c * 11 +
                                     ly * 13 + m * 17 + seed) & 0xFFFFFFFF
                                struct.pack_into('<I', buf, off + c * 4, v)
                        elif isflt and not ish16:
                            for c in range(bpp // 4):
                                f = (x * 0.5 + y * 0.25 + c * 0.125 +
                                     ly * 0.75 + m * 0.375 +
                                     rng.uniform(-0.1, 0.1))
                                struct.pack_into('<f', buf, off + c * 4, f)
                        elif ish16:
                            for c in range(bpp // 2):
                                f = (x * 0.25 + y * 0.125 + c * 0.0625 +
                                     ly * 0.5 + m * 0.25)
                                struct.pack_into('<e', buf, off + c * 2, f)
                        else:
                            for c in range(bpp):
                                buf[off + c] = (x * 53 + y * 31 + c * 17 +
                                                ly * 29 + m * 23 +
                                                seed * 7) & 0xFF
    return [struct.unpack_from('<I', buf, i)[0]
            for i in range(0, len(buf), 4)]


def texel_bind(st, bd, ntex, texdid, kind=4, out=0, idx=0):
    """§12.3 texel-buffer binding (UNIFORM_TEXEL_BUFFER=4 /
    STORAGE_TEXEL_BUFFER=5).  The image-meta record's hw carries
    h=texdid so the TB writes texdid at record byte12 (shwave reads
    r[103:96]); w=ntex fills bytes10-11 (f_bufview_rec overwrites).
    `size`=ntex words = ntex*bpp bytes view range (bpp==4 formats only,
    keeping the .hex data block word-aligned)."""
    assert img_fmts.BPP[texdid] == 4, 'texel_bind wants a 4-byte format'
    spec = dict(w=ntex, h=texdid, fmt=texdid, mips=1, layers=1,
                dim=0, swz=0, texel=True, ntex=ntex, texdid=texdid)
    return (st, bd, ntex, out, (kind << 16) | idx | (1 << 24), spec)


def texel_init(spec, seed):
    """linear texel-buffer device data: ntex*bpp bytes; texel i gets a
    deterministic per-index pattern (img_init's int/float/byte split
    without the mip/layer/pitch geometry — a buffer is one row)."""
    ntex = spec['ntex']; fmt = spec['texdid']
    bpp = img_fmts.BPP[fmt]; attr = img_fmts.ATTR[fmt]
    isint = (attr >> 3) & 1
    ish16 = (attr >> 5) & 1
    isflt = ((attr >> 4) | ish16) & 1
    buf = bytearray(ntex * bpp)
    rng = random.Random(seed * 104729 + ntex * 131 + fmt * 17)
    for i in range(ntex):
        off = i * bpp
        if isint:
            for c in range(bpp // 4):
                struct.pack_into('<I', buf, off + c * 4,
                                 (i * 37 + c * 11 + seed) & 0xFFFFFFFF)
        elif isflt and not ish16:
            for c in range(bpp // 4):
                struct.pack_into('<f', buf, off + c * 4,
                                 i * 0.5 + c * 0.25 +
                                 rng.uniform(-0.05, 0.05))
        elif ish16:
            for c in range(bpp // 2):
                struct.pack_into('<e', buf, off + c * 2,
                                 i * 0.25 + c * 0.125)
        else:
            for c in range(bpp):
                buf[off + c] = (i * 53 + c * 17 + seed * 7) & 0xFF
    return [struct.unpack_from('<I', buf, i)[0]
            for i in range(0, len(buf), 4)]


# VkFormat enum for each device format id (img_fmts.VK2D inverted,
# covering all 64 device ids — incl. the BC1..BC7 block formats 44..59
# which map to VkFormat 131..146).  255 = no sampled VkFormat.
_DF2VK = {did: vk for vk, did in enumerate(img_fmts.VK2D) if did != 255}
IMG_VKFMT = tuple(_DF2VK.get(i, 255) for i in range(64))


def _lin(a, b, n=32):
    return [a + (b - a) * i / (n - 1) for i in range(n)]


_P = 3.141592653589793
_INF = float('inf')
_NINF = float('-inf')
_NAN = float('nan')

# §7d sfu_* src records — 8 component lists (32 values each):
# src[i] = (a.x,a.y,a.z,a.w), src[i+32] = (b.x,b.y,b.z,b.w).
SFU_IN = {
    'sfu_exp': (
        [_lin(-20.0, 10.0),                      # a.x -> exp
         _lin(-140.0, 127.5),                    # a.y -> exp2
         [0.0, 1.0, -1.0, 2.0, -2.0, 88.0, 88.7, 89.0, -87.3, -100.0,
          -103.0, -104.0, _INF, _NINF, _NAN, 1e-30, -1e-30, 86.0, 87.0,
          2.5, -2.5, 3.7, -3.7, 0.5, -0.5, 10.0, -10.0, 50.0, -50.0,
          70.0, -70.0, 87.5],                    # a.z -> exp (specials)
         _lin(-0.5, 0.5)],                       # a.w -> exp2
        [_lin(-90.0, 5.0),                       # b.x -> exp
         [0.0, -1.0, 1.0, 2.0, -126.0, -127.0, -128.0, -140.0, -149.0,
          -150.0, -151.0, 127.0, 127.5, 128.0, 129.0, _INF, _NINF,
          _NAN, -0.5, 0.5, -10.0, 10.0, -50.0, 50.0, -20.0, 20.0,
          -149.9, 32.0, 64.0, -64.0, -100.0, 4.0],  # b.y -> exp2
         _lin(-3.0, 3.0),                        # b.z -> exp
         _lin(-160.0, -110.0)]),                 # b.w -> exp2
    'sfu_log': (
        [_lin(0.5, 2.0),                         # a.x -> log (band)
         _lin(0.5, 2.0),                         # a.y -> log2 (band)
         [1.0, 2.0, 2.7182817459106445, 0.5, 0.25, 1e-38, 1e-45, _INF,
          0.0, -1.0, -0.5, _NAN, 1e-30, 5.0, 0.1, 100.0, 1000.0, 0.75,
          1.25, 1.5, 1.75, 0.999, 1.001, 4.0, 8.0, 16.0, 32.0, 0.2,
          0.05, 1e-20, 1e20, 64.0],              # a.z -> log (specials)
         _lin(0.25, 4.0)],                       # a.w -> log2
        [[10.0 ** (-6 + 12 * i / 31) for i in range(32)],  # b.x log
         [1.0, 0.5, 0.25, 2.0, 4.0, 8.0, 0.0, -1.0, _INF, _NAN, 1e-45,
          1e-38, 0.75, 1.5, 3.0, 6.0, 10.0, 100.0, 1e3, 1e6, 1e-3,
          1e-6, 0.999, 1.001, 0.501, 1.999, 7.0, 15.0, 31.0, 63.0,
          127.0, 255.0],                         # b.y -> log2
         _lin(0.01, 100.0),                      # b.z -> log
         _lin(0.01, 1000.0)]),                   # b.w -> log2
    'sfu_pow': (
        [[2.0, 0.5, 4.0, 1.5, 0.0, 0.0, 0.0, 1.0, 1.0, -2.0, -2.0,
          1e30, 1e-30, _INF, 2.0, _NAN, -1.0, 2.0, 0.25, 10.0, 2.0,
          0.5, 3.0, 1e-3, -0.0, -0.0, -0.0, _INF, _INF, 1.0000001,
          2.5, 0.75],                            # a.x base
         _lin(0.1, 16.0),                        # a.y base
         _lin(0.05, 8.0),                        # a.z base
         [0.0, 1.0, -1.0, -2.5, 1e-38, 1e20, 0.999, 1.001, 7.0, 11.0,
          0.1, 0.2, 0.3, 0.7, 0.8, 0.9, 1.1, 1.2, 5.5, 9.9, 100.0,
          1e4, 1e-4, _INF, _NAN, -3.0, -0.5, 0.5, 2.0, 4.0, 6.0, 8.0]],  # a.w
        [[3.0, 0.5, -2.0, 7.0, 1.0, 0.0, -1.0, 0.0, 5.0, 2.0, 0.5,
          0.5, 2.0, 2.0, _INF, 1.0, _NAN, -1.0, -0.5, -8.0, -20.0,
          64.0, -150.0, 0.0, 10.0, 1.0, -1.0, 0.0, -1.0, 0.0, 1e7,
          0.3, 1.5],                             # b.x exponent
         _lin(-5.0, 5.0),                        # b.y exponent
         _lin(-3.0, 3.0),                        # b.z exponent
         [0.5, -0.5, 0.0, 2.0, -2.0, 10.0, -10.0, 1.0, -1.0, 3.0,
          -3.0, 0.25, -0.25, 1e-3, -1e-3, 20.0, -20.0, 100.0, -100.0,
          _INF, _NINF, _NAN, 0.0, 0.0, 4.0, -4.0, 6.0, -6.0, 8.0,
          -8.0, 0.75, -0.75]]),                  # b.w exponent
    'sfu_trig': (
        [_lin(-4.0 * _P, 4.0 * _P),              # a.x -> sin
         _lin(-4.0 * _P, 4.0 * _P),              # a.y -> cos
         _lin(-1.5, 1.5),                        # a.z -> tan (poles)
         [0.0, _P / 2, -_P / 2, _P, -_P, 2 * _P, -2 * _P, 1.5 * _P,
          -1.5 * _P, 1e6, -1e6, _INF, _NINF, _NAN, 1e-30, -1e-30,
          _P / 4, -_P / 4, _P / 6, -_P / 6, _P / 3, -_P / 3, 1e-4,
          -1e-4, 3 * _P, -3 * _P, 4 * _P, -4 * _P, 0.1, -0.1, 5.0,
          -5.0]],                                # a.w -> cos
        [[0.0, _P / 6, _P / 4, _P / 3, _P / 2, -_P / 6, -_P / 4,
          -_P / 3, -_P / 2, _P, -_P, 2 * _P, 1e-30, 1e20, -1e20, _INF,
          _NINF, _NAN, 100.0, -100.0, 1000.0, 0.1, -0.1, 3.14159,
          -3.14159, 6.28, -6.28, 12.56, -12.56, 50.0, -50.0, 5.0],
         _lin(-1.55, 1.55),                      # b.y -> tan
         _lin(0.0, 2.0 * _P),                    # b.z -> cos(b.z+b.w)
         [0.0] * 32]),                           # b.w -> cos arg 0
    'sfu_atrig': (
        [_lin(-1.0, 1.0),                        # a.x -> asin
         _lin(-1.0, 1.0),                        # a.y -> acos
         _lin(-10.0, 10.0),                      # a.z -> atan
         [0.0, -0.0, 0.0, -0.0, 1.0, -1.0, 1.0, -1.0, 1e30, -1e30,
          _INF, _NINF, 0.5, -0.5, 0.7, -0.7, 2.0, -2.0, 100.0, -100.0,
          0.0, 1.0, -1.0, 0.5, -0.5, 3.0, -3.0, 1e-3, -1e-3, 0.9,
          -0.9, 0.1]],                           # a.w -> atan2 y
        [[1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, -1.0, 1.0, -1.0, 1.0,
          -1.0, 1.0, -1.0, 1.0, -1.0, 0.0, 0.0, _INF, _NINF, _NAN,
          2.0, 0.5, -0.5, 0.7, -0.7, 1e30, -1e30, 0.3, -0.3, 4.0,
          -4.0],                                 # b.x -> atan2 x
         [-1.0, 1.0, 0.0, 1.5, -1.5, _NAN, _INF, _NINF, 0.5, -0.5,
          0.999, -0.999, 0.0001, -0.0001, 0.7071, -0.7071, 0.866,
          -0.866, 1.000001, -1.000001, 1e-10, -1e-10, 2.0, -2.0, 0.3,
          -0.3, 0.99, -0.99, 0.6, -0.6, 0.4, -0.4],   # b.y -> asin
         [-1.0, 1.0, 0.0, 1.5, -1.5, _NAN, _INF, _NINF, 0.5, -0.5,
          0.999, -0.999, 0.0001, -0.0001, 0.7071, -0.7071, 0.866,
          -0.866, 1.000001, -1.000001, 1e-10, -1e-10, 2.0, -2.0, 0.3,
          -0.3, 0.99, -0.99, 0.6, -0.6, 0.4, -0.4],   # b.z -> acos
         [0.0, 1.0, -1.0, _INF, _NINF, _NAN, 1e20, -1e20, 1e-20,
          -1e-20, 0.5, -0.5, 2.0, -2.0, 100.0, -100.0, 1e6, -1e6,
          0.001, -0.001, 45.0, -45.0, 0.7854, -0.7854, 3.0, -3.0,
          7.7, -7.7, 1e-8, -1e-8, 0.9, -0.9]]),    # b.w -> atan
    'sfu_hyper': (
        [_lin(-10.0, 10.0),                      # a.x -> sinh
         _lin(-10.0, 10.0),                      # a.y -> cosh
         _lin(-10.0, 10.0),                      # a.z -> tanh
         _lin(-1e4, 1e4)],                       # a.w -> asinh
        [[1.0, 1.0001, 2.0, 5.0, 10.0, 1e3, 1e6, 0.5, 0.0, -1.0, _NAN,
          _INF, 1.5, 1.2, 1.8, 3.0, 100.0, 1e4, 1e5, 0.99, 0.9, 0.8,
          1.00001, 1.1, 1.3, 1.7, 2.5, 7.0, 20.0, 50.0, 1e2, 1.9],
         [-0.99, 0.99, -1.0, 1.0, -1.5, 1.5, _NAN, 0.0, 0.5, -0.5,
          0.9, -0.9, 0.999, -0.999, 0.1, -0.1, 0.75, -0.75, 1.0,
          -1.0, 2.0, -2.0, _INF, _NINF, 0.3, -0.3, 0.6, -0.6, 0.99,
          -0.99, 0.05, -0.05],                   # b.y -> atanh
         [0.0, -0.0, 1.0, -1.0, 88.0, 89.0, -88.0, -89.0, _INF,
          _NINF, _NAN, 10.0, -10.0, 50.0, -50.0, 5.0, -5.0, 0.5,
          -0.5, 2.0, -2.0, 20.0, -20.0, 30.0, -30.0, 87.0, -87.0,
          87.5, -87.5, 1e-10, -1e-10, 0.1],      # b.z -> sinh
         [0.0, 1.0, -1.0, 88.0, 89.0, -88.0, -89.0, _INF, _NINF, _NAN,
          10.0, -10.0, 50.0, -50.0, 5.0, -5.0, 0.5, -0.5, 2.0, -2.0,
          20.0, -20.0, 30.0, -30.0, 87.0, -87.0, 87.5, -87.5, 1e-10,
          0.1, -0.1, 100.0]]),                   # b.w -> cosh
}


def nclamp_in(seed, bi, w):
    """nclamp input hook — a=src[0:32], b=src[32:64], c=src[64:96];
    NaN planted per slot (see DESC), finite values seeded."""
    rng = random.Random(seed * 977 + bi)
    vals = [struct.unpack('<f', struct.pack(
        '<f', rng.uniform(-8.0, 8.0)))[0] for _ in range(w)]
    for i in range(32):
        if i % 5 == 0:
            vals[i] = _NAN
        if i % 4 == 1 or i % 4 == 3:
            vals[32 + i] = _NAN
        if i % 3 == 2:
            vals[64 + i] = _NAN
    return vals


def intdot_in(seed, bi, w):
    """intdot input hook — src[3i]={lhs,rhs,acc} packed-4x8 u32 words.
    lhs/rhs get full-range u32 (all int8/uint8 lane patterns incl.
    negatives); acc slots (i%3==2) plant near-limit patterns so the
    AccSat arms actually clip: ~INT32_MAX, ~INT32_MIN, ~UINT32_MAX,
    plus random."""
    if bi != 0:
        return [0] * w
    rng = random.Random(seed * 104729 + 3)
    out = []
    for i in range(w):
        if i % 3 == 2:
            r = rng.random()
            if r < 0.2:
                out.append(0x7FFFFFF0 + rng.randint(0, 14))
            elif r < 0.4:
                out.append(0x80000010 + rng.randint(0, 14))
            elif r < 0.6:
                out.append(0xFFFFFFF0 + rng.randint(0, 14))
            else:
                out.append(rng.getrandbits(32))
        else:
            out.append(rng.getrandbits(32))
    return out


def sfu_in(name, bi, w):
    """sfu_* input hook for gen_inputs — binding 0 gets the domain-
    spanning record table; any other binding gets zeros."""
    if bi != 0:
        return [0.0] * w
    a, b = SFU_IN[name]
    flat = []
    for i in range(32):
        flat += [a[0][i], a[1][i], a[2][i], a[3][i]]
    for i in range(32):
        flat += [b[0][i], b[1][i], b[2][i], b[3][i]]
    return flat


# per-shader Gate-2 op map: out-binding index -> per-word op index
# (GLSL.std.450 xnum - 13); encoded in the class word as 4|(op<<8).
SFU_OPS = {
    'sfu_exp':    [14, 16] * 4,
    'sfu_log':    [15, 17] * 4,
    'sfu_pow':    [13] * 8,
    'sfu_trig':   [0, 1, 2, 0, 1, 2, 0, 1],
    'sfu_atrig':  [3, 4, 5, 12, 3, 4, 5, 12],
    'sfu_hyper':  [6, 7, 8, 9, 10, 11, 6, 7],
}


def narrow_in(seed, bi, w):
    """i16-packed input stream for the narrow-storage vectors: each
    32-bit word carries two int16 lanes (lo = element 2k, hi = element
    2k+1) so a scalar-i16 SSBO sees byte offsets 0 and 2 in turn.  The
    pool spans the sign bit, both extremes and zero so sign-extension
    and sub-word packing are both exercised."""
    rng = random.Random(seed * 104729 + bi * 31)
    pool = (0x0000, 0x0001, 0x7FFF, 0x8000, 0xFFFF, 0x1234, 0xFEDC,
            0x00FF, 0xFF00, 0x5A5A, 0xA5A5, 0x8001, 0x7FFE)
    return [((rng.choice(pool) & 0xFFFF) << 16) |
            (rng.choice(pool) & 0xFFFF) for _ in range(w)]


def f64conv_in(seed, bi, w):
    """f64conv input hook — invalue[4] holds raw f32 bit patterns
    {qNaN, +Inf, 0.0, 1.5}; the shader widens each to f64 and writes
    isnan+isinf into result[4] (expected {1,1,0,0}).  The output
    binding's init words are don't-care."""
    if bi == 0:
        return [0x7FC00000, 0x7F800000, 0x00000000, 0x3FC00000][:w]
    return [0] * w


# alu64 input pool — 36 uint64 edge patterns shared with
# corpus/_gen_alu64.py (which documents the same table; the .spv reads
# them from the SSBO, so this is the authoritative test data).  Mixes
# int edge patterns (hi32-only diffs, INT64_MIN/MAX, -1) with fp64
# specials (qNaN/sNaN/+-Inf/+-0/min-normal/subnormal/>24b significand)
# and shift counts {33,40,5,63}.  Lane iv reads POOL[(k+iv)%36] so the
# 8 lanes see rotated operand pairs — catches lane-serial indexing bugs
# that identical-per-lane inputs would mask.
ALU64_POOL = [
    0x0000000000000000, 0x8000000000000000, 0x0000000000000001,
    0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF, 0x8000000000000001,
    0x0123456789ABCDEF, 0xFEDCBA9876543210, 0x3FF0000000000000,
    0x4000000000000000, 0x4008000000000000, 0x7FF0000000000000,
    0xFFF0000000000000, 0x7FF8000000000000, 0x7FF0000000000001,
    0x000FFFFFFFFFFFFF, 0x0010000000000000, 0x3FD0000000000000,
    0x4340000000000000, 0xBFF0000000000000, 0x0000000100000000,
    0x00000000FFFFFFFF, 0x00000000FFFFFFFE, 0xFFFFFFFF00000000,
    0x0000000100000001, 0x5555555555555555, 0xAAAAAAAAAAAAAAAA,
    0x3FF8000000000000, 0x4000000000000001, 0xC008000000000000,
    0x000000007FFFFFFF, 0xFFFFFFFF80000000, 0x0000000000000021,
    0x0000000000000028, 0x0000000000000005, 0x000000000000003F,
]
ALU64_NELEM = len(ALU64_POOL)


def alu64_in(seed, bi, w):
    """alu64 input hook — binding 0 is 8 lanes x 36 uint64 = 576 words;
    element (iv,k) = POOL[(k+iv)%36] laid out lo32,hi32 per uint64.
    Binding 1 (output) init words are don't-care."""
    if bi != 0:
        return [0] * w
    out = []
    for e in range(w // 2):
        iv, k = divmod(e, ALU64_NELEM)
        v = ALU64_POOL[(k + iv) % ALU64_NELEM]
        out.append(v & 0xFFFFFFFF)
        out.append((v >> 32) & 0xFFFFFFFF)
    return out


# atom64 pools — u64 edge values shared with corpus/_gen_atom64.py (the
# .spvasm documents the operand-slot map; this is the authoritative init
# data).  Mixes carry-across-bit31->32 patterns, INT64_MIN/MAX, -1,
# sign-bit boundaries and dense bit patterns so every atomic opcode sees
# signed/unsigned and carry edge cases.  binding0 = the 8-lane x 16 u64
# operand bank (256 words); binding1 = the 280-u64 SSBO atomic workspace
# + result log (560 words) whose slots are pre-filled with the same edge
# stream so every implementation starts from identical slot contents.
ATOM64_POOL = [
    0x0000000000000000, 0x0000000000000001, 0xFFFFFFFFFFFFFFFF,
    0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0x00000000FFFFFFFF,
    0x0000000100000000, 0xFFFFFFFF00000000, 0x0000000100000001,
    0x0000000080000000, 0xFFFFFFFF80000000, 0x000000007FFFFFFF,
    0x0123456789ABCDEF, 0xFEDCBA9876543210, 0x5555555555555555,
    0xAAAAAAAAAAAAAAAA, 0x0000000000000002, 0x0000000000010000,
    0x8000000000000001, 0x7FFFFFFFFFFFFFFE, 0x00000000FFFFFFFE,
    0xFFFFFFFFFFFFFFFE, 0x00000000000000FF, 0xFF00000000000000,
]


def atom64_in(seed, bi, w):
    """atom64 input hook — deterministic edge-u64 stream for both the
    operand bank (bi=0) and the SSBO atomic workspace (bi=1); the two
    bindings get different rotations so slot init != operand values."""
    out = []
    for e in range(w // 2):
        v = ATOM64_POOL[(e + seed * 7 + bi * 13) % len(ATOM64_POOL)]
        out.append(v & 0xFFFFFFFF)
        out.append((v >> 32) & 0xFFFFFFFF)
    return out


# alu64x pools — the authoritative init data for corpus/alu64x.spvasm
# (generated by corpus/_gen_alu64x.py; keep the two in lock-step).  P64 is
# the uint64 operand bank shared by the integer div/rem/mod (u64/i64
# bitcasts), FP64 div (double bitcasts) and the f64/i64/u64 cvt sources;
# P32 is the uint32 bank for the f32/i32/u32 cvt sources.  Unlike alu64
# there is NO per-lane rotation: every lane sees identical operands so int
# divisors stay non-zero and converts stay in range on all three
# implementations (lavapipe, spirv_model, RTL).
ALU64X_POOL = [
    0x0000000000000000, 0x0000000000000001, 0x0000000000000002,
    0x0000000000000003, 0x0000000000000005, 0x0000000000000007,
    0x000000000000000A, 0x0000000000000064, 0x00000000000003E8,
    0x0000000000002710, 0x00000000FFFFFFFF, 0x0000000100000000,
    0x0000000100000007, 0x0123456789ABCDEF, 0xFEDCBA9876543210,
    0x5555555555555555, 0xAAAAAAAAAAAAAAAA, 0xFFFFFFFFFFFFFFFF,
    0x7FFFFFFFFFFFFFFF, 0x8000000000000000, 0xFFFFFFFFFFFFFFFE,
    0xFFFFFFFFFFFF0000, 0x0000FFFFFFFF0000, 0x0000000000000000,
    0x3FF0000000000000, 0x4000000000000000, 0x4008000000000000,
    0x3FE0000000000000, 0x4010000000000000, 0x4018000000000000,
    0x4024000000000000, 0x4004000000000000, 0xC01E000000000000,
    0xBFF0000000000000, 0xC008000000000000, 0x4076300000000000,
    0xC076300000000000, 0x405C400000000000, 0x7FF0000000000000,
    0xFFF0000000000000, 0x7FF8000000000000, 0x7FEFFFFFFFFFFFFF,
    0x0010000000000000, 0x000FFFFFFFFFFFFF, 0x4330000000000000,
    0x4002666666666666, 0xC002666666666666, 0x3FF8000000000000,
    0xBFF8000000000000, 0x3FB999999999999A, 0x3FF199999999999A,
    0x4340000000000000, 0x4023FFFFFFFFFFFF,
]
ALU64X_NE64 = len(ALU64X_POOL)
ALU64X_POOL32 = [
    0x00000000, 0x3F800000, 0x40200000, 0xBFC00000,
    0x42C80000, 0xC1200000, 0x461C4000, 0x3F8CCCCD,
    0x00000000, 0x00000001, 0xFFFFFFFF, 0x0000002A,
    0xFFFFFFD6, 0x7FFFFFFF, 0x80000000, 0xFFFFFFFF,
    0x80000000,
]
ALU64X_NE32 = len(ALU64X_POOL32)


def alu64x_in(seed, bi, w):
    """alu64x input hook — binding0 is 8 lanes x 53 uint64 = 848 words,
    binding1(index1) is 8 lanes x 17 uint32 = 136 words, binding2 is the
    uint64 output (don't-care).  element (iv,k) = POOL[k] for every lane
    (no rotation — see pool comment)."""
    if bi == 0:
        out = []
        for e in range(w // 2):
            iv, k = divmod(e, ALU64X_NE64)
            v = ALU64X_POOL[k]
            out.append(v & 0xFFFFFFFF)
            out.append((v >> 32) & 0xFFFFFFFF)
        return out
    if bi == 1:
        out = []
        for e in range(w):
            iv, k = divmod(e, ALU64X_NE32)
            out.append(ALU64X_POOL32[k] & 0xFFFFFFFF)
        return out
    return [0] * w


# per-shader case description:
#   groups: (gx,gy,gz)   push: n push words   oob: expected-robust fn
#   fmt: 'f' float / 'i' uint init stream   sz: words per binding
#   bindings: [(set,binding,words,is_out)]   extra: dict
DESC = {
    'bufcopy':    dict(groups=(4, 1, 1), fmt='f', push=0,
                       bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'bufscale':   dict(groups=(4, 1, 1), fmt='f', push=0,
                       bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'vec4arith':  dict(groups=(4, 1, 1), fmt='f', push=0,
                       bindings=[(0, 0, 256, 0), (0, 1, 128, 1)]),
    'intmix':     dict(groups=(4, 1, 1), fmt='i', push=0,
                       bindings=[(0, 0, 64, 0), (0, 1, 32, 1)]),
    'composite':  dict(groups=(4, 1, 1), fmt='f', push=0,
                       bindings=[(0, 0, 256, 0), (0, 1, 32, 1)]),
    'oob':        dict(groups=(4, 1, 1), fmt='oob', push=0,
                       bindings=[(0, 0, 64, 0), (0, 1, 64, 1)]),
    'pushscale':  dict(groups=(4, 1, 1), fmt='f', push=2,
                       bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    # pushwide: 64-word (256B) push block, dst[i]=pc.v[i] — exercises the
    # widened push_q[64]/push_i[2047:0] path incl. words 32..63.
    # binding o=1: dst[] is shader-written (was o=0 -> .exp carried no
    # output words, so base/mut checks were vacuous).  mut arm: the
    # AccessChain-index fallback (elem idx -> const 0) IS observed —
    # verified pc.v[0] for all lanes via APU_DBG_AC trace (the earlier
    # "lane-index" hypothesis was wrong; access-chain resolves const
    # indices correctly).
    'pushwide':   dict(groups=(1, 1, 1), fmt='i', push=64, mut=True,
                       bindings=[(0, 0, 64, 1)]),
    # math450: 32 invocations x 9 vec4 outputs = 288 vec4 = 1152 words
    'math450':    dict(groups=(4, 1, 1), fmt='f', push=0,
                       bindings=[(0, 0, 256, 0), (0, 1, 1152, 1)]),
    'compare':    dict(groups=(4, 1, 1), fmt='f', push=0,
                       bindings=[(0, 0, 256, 0), (0, 1, 32, 1)]),
    'arrlen':     dict(groups=(4, 1, 1), fmt='i', push=0,
                       bindings=[(0, 0, 64, 0), (0, 1, 32, 1)]),
    'builtin_gid':   dict(groups=(4, 1, 1), fmt='z', push=0,
                          bindings=[(0, 0, 32, 1)]),
    'builtin_lid':   dict(groups=(3, 2, 1), fmt='z', push=0,
                          bindings=[(0, 0, 96, 1)]),
    'builtin_lindex': dict(groups=(2, 2, 1), fmt='z', push=0,
                           bindings=[(0, 0, 64, 1)]),
    'localsize32':  dict(groups=(2, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 64, 0), (0, 1, 64, 1)]),
    'localsize64':  dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 64, 0), (0, 1, 64, 1)]),
    # COMPUTE-H3: local_size_x=128 = 16 waves x 8 lanes — half of the
    # Vulkan 1.4 required maxComputeWorkGroupInvocations (256 = 32
    # waves); exercises deep residency plus per-lane GlobalInvocationID
    # fan-out.
    'localsize128': dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 128, 0), (0, 1, 128, 1)]),
    # Vulkan 1.4 required maxComputeWorkGroupInvocations: local_size_x
    # =256 = 32 waves x 8 lanes — the full MaxWaves=32 residency.
    'localsize256': dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    # same 256 budget on the y axis: local_size_y=256 exercises the
    # entry ly bit-8 decode + ent_ly_w[8] product term (lx=lz=1).
    'localsize256y': dict(groups=(1, 1, 1), fmt='i', push=0,
                          bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    # same budget split two ways: local_size 16x16 exercises the
    # ent_xy_w product with both dims >1 and per-axis GID/LID decode.
    'localsize16x16': dict(groups=(1, 1, 1), fmt='i', push=0,
                           bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    # non-power-of-two local size: 100 invocations = 13 waves with a
    # 4-lane tail — the W_BIDIV sequential-divider GID/LID path that
    # every pow2 vector skips.
    'localsize100': dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 100, 0), (0, 1, 100, 1)]),
    # CTS probe corpus (compute.pipeline.basic): the exact guest
    # shaders.  cts_atomic1 = empty_workgroup's atomicAdd block.
    # cts_shared1 = shared_var_single_invocation (SPIR-V 1.0: SSBO
    # rides Uniform+BufferBlock, workgroup slab + both barriers).
    'cts_atomic1':  dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[(0, 0, 1, 1, 7 << 16)]),
    'cts_shared1':  dict(groups=(1, 1, 1), fmt='z', push=0,
                         # mut=False: every arithmetic flip site lands
                         # on shared-slab index math whose reads
                         # collapse to equal-valued cells — oracle-
                         # invisible, and the one oracle-visible site
                         # (word 427) is model-invisible too.
                         mut=False,
                         bindings=[(0, 0, 1, 1, 7 << 16)]),
    # cts_arrlen1 = read_unbound_ssbo: two bindings; bind1's record
    # sizes a 16-byte buffer so OpArrayLength of the runtime member
    # is (16-16)/4 = 0; ssbo0.x must read back 0.
    'cts_arrlen1':  dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[(0, 0, 1, 1, 7 << 16),
                                   (0, 1, 4, 0, 7 << 16)]),
    # cts_arrlensb = read_unbound_ssbo as the guest compiles it
    # (glslang --target-env vulkan1.1 -> StorageBuffer class instead
    # of Uniform+BufferBlock).  Same bindings/expectation.
    'cts_arrlensb': dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[(0, 0, 1, 1, 7 << 16),
                                   (0, 1, 4, 0, 7 << 16)]),
    # cts_sharedg = shared_var_single_group: local 3x2x5 = 30
    # invocations = 4 waves sharing one workgroup slab across a
    # barrier-separated shared exchange.
    'cts_sharedg':  dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[(0, 0, 30, 1, 7 << 16)]),
    # cts_wgloop = webgl_spirv_loop (Tint-built loop): a Function var
    # carries a zero OpConstantNull initializer — the commit must
    # accept it as a no-op on pre-zeroed scratch.  mut=False: the one
    # IAdd->ISub mutation site is the loop counter increment, which
    # would make the `until ==1` exit unreachable.
    'cts_wgloop':   dict(groups=(1, 1, 1), fmt='z', push=0, cf=True,
                         mut=False,
                         bindings=[(0, 0, 1, 1, 7 << 16)]),
    # cts_imgcopy = copy_image_to_ssbo_large (r32ui uimage2D load ->
    # SSBO store): the guest wedge probe — imageLoad on a 2x4 R32UI
    # storage image, one wave of 8 lanes.
    'cts_imgcopy':  dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[
        img_bind(0, 1, dict(w=2, h=4, fmt=10), kind=3),
        (0, 0, 8, 1, 7 << 16)]),
    # T3: rgba8ui (device format 15) storage image — imageLoad packs the
    # 4 x u8 channels into the SSBO, imageStore writes v+1 back (the
    # out=1 image is checked too, so the 1-byte/channel encode is seen)
    'imgcopy_rgba8ui': dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[
        img_bind(0, 1, dict(w=2, h=4, fmt=15), kind=3, out=1),
        (0, 0, 8, 1, 7 << 16)]),
    # T3+: rgba32ui (device format 11) storage image — the wide-integer
    # counterpart of imgcopy_rgba8ui: imageLoad returns a full uvec4
    # (16-byte texel) which the SSBO observes bit-exact (4 words/lane),
    # and imageStore writes v+1 back so the out=1 image readback sees
    # the 16-byte per-channel store encode.
    'imgcopy_rgba32ui': dict(groups=(1, 1, 1), fmt='z', push=0,
                         # mut=False: every IAdd->ISub flip site is SSBO
                         # index math (i*4+c -> i*4-c); the sign flip
                         # lands lane i+1's component on lane i's slot —
                         # undefined cross-lane store order (model is
                         # sequential-lane, RTL is SIMD wave).
                         mut=False,
                         bindings=[
        img_bind(0, 1, dict(w=2, h=4, fmt=11), kind=3, out=1),
        (0, 0, 32, 1, 7 << 16)]),
    # T3+: rgba16f (device format 6) storage image — the half-float
    # counterpart: imageLoad widens fp16->fp32 exactly (SSBO sees the
    # four widened fp32 bit patterns per lane), imageStore writes
    # v+1.0 so the fp32->fp16 RNE store encode is checked on readback.
    'imgcopy_rgba16f': dict(groups=(1, 1, 1), fmt='z', push=0,
                         # mut=False: same as imgcopy_rgba32ui — the only
                         # flippable ops are i*4+c SSBO index offsets;
                         # sign-flip aliases adjacent lanes (UB order).
                         mut=False,
                         bindings=[
        img_bind(0, 1, dict(w=2, h=4, fmt=6), kind=3, out=1),
        (0, 0, 32, 1, 7 << 16)]),
    # T3+: r32f (device format 7) storage image — single-channel float:
    # imageLoad's .x fp32 widened value is observed bit-exact in the
    # SSBO (1 word/lane), imageStore writes .x+1.0 back.
    'imgcopy_r32f': dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[
        img_bind(0, 1, dict(w=2, h=4, fmt=7), kind=3, out=1),
        (0, 0, 8, 1, 7 << 16)]),
    # StorageImageExtendedFormats: rg32f (device format 8,
    # R32G32_SFLOAT) storage image — the only GLSL storage qualifier that
    # maps to a device-table format outside the core set, so it is what
    # makes glslang emit OpCapability StorageImageExtendedFormats (49).
    # imageLoad's .x/.y fp32 pair is observed bit-exact in the SSBO
    # (2 words/lane); imageStore writes .x+1.0/.y+2.0 back.
    # mut=False: the selected IAdd->ISub flip lands on the o[i*2+1] SSBO
    # spill offset -> o[i*2-1], so lane i's .y store aliases lane i-1's
    # slot — undefined cross-lane store order (sequential model vs SIMD
    # wave legitimately diverge), same class as imgcopy_rgba32ui.
    'imgcopy_rg32f': dict(groups=(1, 1, 1), fmt='z', push=0,
                         mut=False,
                         bindings=[
        img_bind(0, 1, dict(w=2, h=4, fmt=8), kind=3, out=1),
        (0, 0, 16, 1, 7 << 16)]),
    # Storage-image component swizzle probe: same rgba16f storage shader
    # as imgcopy_rgba16f (byte-identical .spv — the VkComponentMapping is
    # view state, not shader state) but the image bind carries swz=0x4CD
    # = (B,ZERO,R,ONE): read delivers out=(src.b,0,src.r,1), and the
    # imageStore writeback exercises whether OpImageWrite applies the
    # inverse mapping.  out=1 image readback sees the written texels.
    # mut=False: identical i*4+c SSBO index UB as imgcopy_rgba16f.
    'imgcopy_swz':  dict(groups=(1, 1, 1), fmt='z', push=0,
                         mut=False,
                         bindings=[
        img_bind(0, 1, dict(w=2, h=4, fmt=6, swz=0x4CD), kind=3, out=1),
        (0, 0, 32, 1, 7 << 16)]),
    # imgatom = CTS image_atomic_op_local_size_1 idiom: r32ui storage
    # image + imageAtomicAdd -> OpImageTexelPointer(60) absolute-texel
    # pointer + OpAtomicIAdd(234) lane-serial RMW.  The out=1 image
    # readback verifies the atomic write landed (img[0,0] = init+1).
    'imgatom':      dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=2, fmt=10), kind=3, out=1),
        (0, 1, 1, 1, 7 << 16)]),
    # row-major matrices in an SSBO array (CTS single_basic_array
    # row_major_*): std430 row_major mat3x2 m[2] = 2 x 32 B (2 rows of
    # vec3 at MatrixStride 16); out = 32 floats + row_major mat3x2 w[2]
    'ssbo_rowmajor': dict(groups=(1, 1, 1), fmt='f', push=0,
                         bindings=[(0, 0, 16, 0), (0, 1, 48, 1)]),
    # T3: rgba8ui (device format 15) through a combined image sampler —
    # texelFetch packs the 4 x u8 channels (SAMPLED_IMAGE evidence)
    'texfetch_rgba8ui': dict(groups=(1, 1, 1), fmt='z', push=0, cf=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=2, fmt=15), kind=1),
        (0, 1, 8, 1, 7 << 16)]),
    # T3+: rgba32ui (device format 11) through a combined image sampler —
    # texelFetch returns a full uvec4 (4 x u32) spilled to the SSBO
    # (4 words/lane, bit-exact): the SAMPLED_IMAGE uint32 decode, the
    # sampled counterpart of imgcopy_rgba32ui's storage path.
    'texfetch_rgba32ui': dict(groups=(1, 1, 1), fmt='z', push=0, cf=False,
                         # mut=False: sampled counterpart of
                         # imgcopy_rgba32ui — the flippable ops are the
                         # same i*4+c SSBO spill offsets; sign-flip
                         # aliases adjacent lanes (UB store order).
                         mut=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=2, fmt=11), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # T3+: r32ui (device format 10) through a combined image sampler —
    # texelFetch returns the single u32 channel in .x, observed bit-
    # exact in the SSBO (1 word/lane): the SAMPLED_IMAGE uint decode.
    'texfetch_r32ui': dict(groups=(1, 1, 1), fmt='z', push=0, cf=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=2, fmt=10), kind=1),
        (0, 1, 8, 1, 7 << 16)]),
    # cts_b2b = copy_ssbo_* (BufferToBufferInvertTest, SSBO->SSBO):
    # gl_NumWorkGroups*gl_WorkGroupSize sizing, OpArrayLength on the
    # output runtime array, per-lane ~copy of 256 words.
    'cts_b2b':      dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    # cts_mls64 = max_local_size_*: local_size_x=64 (spec-const folded
    # by Mesa to a literal), 8 waves of one workgroup, every lane
    # stores 1 at values[gl_LocalInvocationIndex].  One 64-word SSBO.
    'cts_mls64':    dict(groups=(1, 1, 1), fmt='z', push=0,
                         bindings=[(0, 0, 64, 1, 7 << 16)]),

    # ---- increment-4b corpus (§7c): control flow / barriers / matrix
    # cf=True → the bad arm is an unstructured branch (merge-op
    # removal) expected to fault APU_SH_FAULT_BRANCH at commit.
    'ifelse':       dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                         bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'loopfor':      dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                         bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'loopwhile':    dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                         bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'switchcase':   dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                         bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'shortcircuit': dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                         bindings=[(0, 0, 64, 0), (0, 1, 32, 1)]),
    'earlyret':     dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                         bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'barrier_prefix': dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                           bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    'barrier_reduce': dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                           bindings=[(0, 0, 64, 0), (0, 1, 128, 1)]),
    # COMPUTE-H3 cross-wave barrier: local_size_x=128 tree-reduces 128
    # shared words through OpControlBarrier across 16 of the 32 waves —
    # the branch_past_barrier / max_local_size CTS shape.
    'barrier_reduce128': dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                              bindings=[(0, 0, 128, 0), (0, 1, 256, 1)]),
    # Vulkan 1.4 shape: local_size_x=256 tree-reduces 256 shared words
    # through OpControlBarrier across all 32 waves (1 KiB slab).
    'barrier_reduce256': dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                              bindings=[(0, 0, 256, 0), (0, 1, 512, 1)]),
    # Subgroup Reduce, 8 lanes.  f16 inputs are half encodings in the
    # low 16 bits; i8/i16 inputs are the sign-extended 32-bit form.
    'sg_f32_add': dict(groups=(1, 1, 1), fmt='f', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f32', s, bi, w)),
    'sg_f32_mul': dict(groups=(1, 1, 1), fmt='f', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f32', s, bi, w)),
    'sg_f32_min': dict(groups=(1, 1, 1), fmt='f', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f32', s, bi, w)),
    'sg_f32_max': dict(groups=(1, 1, 1), fmt='f', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f32', s, bi, w)),
    'sg_f16_add': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f16', s, bi, w)),
    'sg_f16_mul': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f16', s, bi, w)),
    'sg_f16_min': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f16', s, bi, w)),
    'sg_f16_max': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('f16', s, bi, w)),
    'sg_i8_add': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False, mut=False,
                      bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                      infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i16_add': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False, mut=False,
                       bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                       infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    # Real OpTypeInt 8/16 subgroup operands (sg_reduce_spv.build_narrow):
    # the lane word is SConvert'ed to the narrow type before the reduce
    # and back after, so these exercise shaderSubgroupExtendedTypes on
    # the signed reduce set whose results stay canonical (IAdd/SMin/SMax/
    # Logical*).  Same i32 SSBO layout and sg_lane_in inputs as sg_i8/i16.
    'sg_i8_add_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                        mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                        infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_smin_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_smax_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i16_add_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_smin_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_smax_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    # Wrap/unsigned/bitwise narrow reduces (sg_reduce_spv.NARROW_MODULES
    # tail): IMul exercises the iN product wrap before SConvert re-widens;
    # UMin/UMax ride unsigned OpTypeInt + OpUConvert (zero-extended
    # canonical form); Bitwise* preserve the sign-extended form.  The
    # lavapipe oracle pins the reference — these complete the
    # shaderSubgroupExtendedTypes reduce matrix (Logical* 362-364 need
    # OpTypeBool and remain out of scope).
    'sg_i8_imul_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_umin_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_umax_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_band_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_bor_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                        mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                        infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_bxor_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i16_imul_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_umin_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_umax_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_band_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_bor_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_bxor_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    # Narrow permute forms (sg_reduce_spv.build_perm_narrow): real
    # OpTypeInt 8/16 Broadcast/BroadcastFirst operands — the permute path
    # the reduce vectors do not reach.  Broadcast uses constant lane 5.
    'sg_i8_bfirst_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                           mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                           infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_bcast_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i16_bfirst_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                            mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                            infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_bcast_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                           mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                           infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    # Narrow RotateKHR (4431, delta=3): lane l <- lane[(l+3)&7] — the
    # Vulkan 1.4 mandatory rotate on extended types.
    'sg_i8_rot_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                        mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                        infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i16_rot_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    # Narrow Shuffle family (345-348, selector=3): per-lane-id operand
    # path on real OpTypeInt 8/16 — completes the permute matrix.
    'sg_i8_shuf_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_shufxor_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                            mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                            infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_shup_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                         infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i8_shdown_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                           mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                           infn=lambda s, bi, w: sg_lane_in('i8', s, bi, w)),
    'sg_i16_shuf_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_shufxor_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                             mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                             infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_shup_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                          mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                          infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    'sg_i16_shdown_n': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                            mut=False, bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                            infn=lambda s, bi, w: sg_lane_in('i16', s, bi, w)),
    # Lane 0 stays inactive at the reduce.  Lanes 1 and 2 hold 2 and 3;
    # the else path stores 1.0.  A t1[0] identity commit stores 0 there.
    'sg_f32_add_mask': dict(groups=(1, 1, 1), fmt='f', push=0, cf=False,
                            mut=False,
                            bindings=[(0, 0, 8, 0), (0, 1, 8, 1)],
                            infn=lambda s, bi, w: sg_mask_in(s, bi, w)),
    'matvec':       dict(groups=(1, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 128, 0), (0, 1, 128, 1)]),
    'matmat':       dict(groups=(1, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 64, 0), (0, 1, 128, 1)]),
    'precise_dot':  dict(groups=(1, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 256, 0), (0, 1, 128, 1)]),
    # phiflow is assembled from phiflow.spvasm (hand-written): glslang
    # never emits OpPhi, so phi coverage needs the .spvasm source.
    'phiflow':      dict(groups=(1, 1, 1), fmt='f', push=0, cf=True,
                         bindings=[(0, 0, 64, 0), (0, 1, 32, 1)]),
    # copylogical is assembled from copylogical.spvasm (hand-written):
    # glslang does not emit OpCopyLogical (opcode 400) for value copies,
    # so coverage needs the .spvasm source.  out[i] = in[i] + copy(in[i+32]).
    'copylogical':  dict(groups=(1, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 64, 0), (0, 1, 32, 1)]),
    # Whole-aggregate values (struct / array by value).  Pure copies: no
    # arithmetic op to flip, so no mut arm.
    #   agg_struct: GLSL `o.s[k] = i.s[k]`, one OpLoad + OpStore of an
    #               8-word struct (2 RF rows) per invocation.
    #   cl_arr:     OpCopyLogical float[32], ArrayStride 4 -> 8.
    #   cl_mix:     OpCopyLogical {float, vec3, mat3, uint[3]} between a
    #               column-major/stride-16 and a row-major/stride-4 layout.
    'agg_struct':   dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    'cl_arr':       dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         bindings=[(0, 0, 32, 0), (0, 1, 64, 1)]),
    'cl_mix':       dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         bindings=[(0, 0, 32, 0), (0, 1, 24, 1)]),
    #   agg_arr:    GLSL float[8] assignment: load by value, 8 extracts.
    #   agg_local:  20-word struct {mat3, vec2, uint[3], float} through
    #               two Function locals: extract + construct per member.
    #   agg_ins:    OpCompositeInsert (constant and extracted element)
    #               into a loaded float[8].
    'agg_arr':      dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    'agg_local':    dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         bindings=[(0, 0, 160, 0), (0, 1, 160, 1)]),
    'agg_ins':      dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         bindings=[(0, 0, 8, 0), (0, 1, 8, 1)]),
    #   agg_con:    OpCompositeConstruct of {vec2, float, mat2, float[2]}
    #               (matrix id and small array value as constituents).
    'agg_con':      dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         bindings=[(0, 0, 8, 0), (0, 1, 10, 1)]),
    #   agg_sel:    OpSelect and OpPhi of float[8], per-lane condition.
    'agg_sel':      dict(groups=(4, 1, 1), fmt='f', push=0, mut=False,
                         cf=True,
                         bindings=[(0, 0, 16, 0), (0, 1, 64, 1)]),
    # expect_assume is assembled from expect_assume.spvasm (hand-written):
    # glslang emits neither OpExpectKHR nor OpAssumeTrueKHR, so coverage
    # for shaderExpectAssume needs the .spvasm source.  out=in with
    # out[0]=OpExpectKHR(in[0]*2+in[1]) — a swapped 5630/5631 decode
    # leaves out[0] undefined, so this is the regression check.
    'expect_assume': dict(groups=(4, 1, 1), fmt='i', push=0, mut=False,
                          cf=False,
                          bindings=[(0, 0, 4, 0), (0, 1, 4, 1)]),
    # intdot is assembled from intdot.spvasm (hand-written): glslang
    # 15.1.0 has no GL_EXT_integer_dot_product, so coverage for the six
    # SPV_KHR_integer_dot_product scalar-packed ops needs the .spvasm
    # source.  src[3i]={lhs,rhs,acc}; dst[6i] = SDot UDot SUDot
    # SDotAccSat UDotAccSat SUDotAccSat.  PackedVectorFormat4x8Bit is
    # required by spirv-val on the scalar packed form.
    'intdot':      dict(groups=(1, 1, 1), fmt='i', push=0, mut=False,
                        cf=False, infn=intdot_in,
                        bindings=[(0, 0, 96, 0), (0, 1, 192, 1)]),
    # §12.3 F5 corpus — memory-resident descriptor records.
    # bind aux = {kind[23:16], dyn[8], elem_idx[7:0]}; kind 7 =
    # STORAGE_BUFFER, 9 = STORAGE_BUFFER_DYNAMIC.
    # descarr: one 4-element array binding + an output; gid/8 indexes
    # it divergently (32 invocations -> elements 0..3).
    'descarr':      dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 32, 0, (7 << 16) | 0),
                                   (0, 0, 32, 0, (7 << 16) | 1),
                                   (0, 0, 32, 0, (7 << 16) | 2),
                                   (0, 0, 32, 0, (7 << 16) | 3),
                                   (0, 1, 32, 1, 7 << 16)]),
    # DI-H2 descarr_vc: same ins[4]/o[] module (corpus/descarr_vc.spv is
    # a byte copy of descarr.spv) but the array binding provisions only
    # elements 0..1, so the memory directory's row count is 2 — the
    # state vnfront produces for a VARIABLE_DESCRIPTOR_COUNT layout
    # allocated with actual=2 (max=4).  ins[i/8] for i/8 in {2,3} then
    # indexes past the ACTUAL count -> robust-zero, exercising the
    # actual-count bound end-to-end (o[16..31] collapse to 0).
    'descarr_vc':   dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 32, 0, (7 << 16) | 0),
                                   (0, 0, 32, 0, (7 << 16) | 1),
                                   (0, 1, 32, 1, 7 << 16)]),
    # DI-H2 descarr_rt: runtimeDescriptorArray form — corpus/descarr_rt.spv
    # declares `ins[]` unsized (glslang GL_EXT_nonuniform_qualifier) so the
    # array has NO SPIR-V-declared extent; only the directory row count=2
    # bounds ins[i/8].  Same actual=2<access-range semantics as descarr_vc
    # but exercises the runtime-sized-array declaration path end-to-end.
    'descarr_rt':   dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 32, 0, (7 << 16) | 0),
                                   (0, 0, 32, 0, (7 << 16) | 1),
                                   (0, 1, 32, 1, 7 << 16)]),
    # multiset: four sets, one SSBO each; set 2 is bound dynamic with
    # a +128 B dispatch-time offset (reads the buffer's upper half);
    # set 0 also carries the 32-word output.
    'multiset':     dict(groups=(1, 1, 1), fmt='f', push=0, cf=False,
                         dyn_off=[(2, 0, 128)],
                         bindings=[(0, 0, 32, 0, 7 << 16),
                                   (0, 1, 32, 1, 7 << 16),
                                   (1, 0, 32, 0, 7 << 16),
                                   (2, 0, 96, 0,
                                    (9 << 16) | (1 << 8)),
                                   (3, 0, 32, 0, 7 << 16)]),
    # dynord: CTS api.descriptor_set...layout_binding_order analogue —
    # three STORAGE_BUFFER_DYNAMIC bindings in ONE set, pBindings
    # declared out of binding-number order ([2,0,1,3]).  dyn_off is
    # authored in binding-NUMBER order (Vulkan pDynamicOffsets order);
    # the per-entry ord is the list-order dynamic ordinal the shwave
    # harness assigns.  Ramp infn makes a wrong dyn_off slot read a
    # different element.
    'dynord':       dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         dyn_off=[(0, 1, 0), (0, 2, 256), (0, 0, 512)],
                         infn=lambda s, bi, w:
                             [(bi + 1) * 100000 + j for j in range(w)],
                         bindings=[(0, 2, 256, 0, (9 << 16) | (1 << 8)),
                                   (0, 0, 256, 0, (9 << 16) | (1 << 8)),
                                   (0, 1, 256, 0, (9 << 16) | (1 << 8)),
                                   (0, 3, 8, 1, 7 << 16)]),
    # dynordu: faithful CTS layout_binding_order analogue — three
    # UNIFORM_BUFFER_DYNAMIC bindings (kind 8) in ONE set, pBindings
    # declared out of binding-number order ([2,0,1,3]), uniform-block
    # reads (Uniform storage class) rather than SSBO.  Exercises the
    # uniform descriptor-fetch + dyn_off path that storage_dynamic
    # vectors cannot reach.
    'dynordu':      dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         dyn_off=[(0, 1, 0), (0, 2, 256), (0, 0, 512)],
                         infn=lambda s, bi, w:
                             [(bi + 1) * 100000 + j for j in range(w)],
                         bindings=[(0, 2, 256, 0, (8 << 16) | (1 << 8)),
                                   (0, 0, 256, 0, (8 << 16) | (1 << 8)),
                                   (0, 1, 256, 0, (8 << 16) | (1 << 8)),
                                   (0, 3, 8, 1, 7 << 16)]),
    # dynordc: byte-exact CTS layout_binding_order.amber analogue —
    # uniform_dynamic bindings with the SAME dynamic offsets
    # (b0=1024,b1=2048,b2=0 -> pDynamicOffsets=[1024,2048,0] binding-
    # number order) and buffer series bufN[i]=i+N so a dyn_off
    # permutation reads a distinguishable element.  BIND order [2,0,1,3].
    'dynordc':      dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         dyn_off=[(0, 1, 1024), (0, 2, 2048), (0, 0, 0)],
                         infn=lambda s, bi, w: [bi + j for j in range(w)],
                         bindings=[(0, 2, 1024, 0, (8 << 16) | (1 << 8)),
                                   (0, 0, 1024, 0, (8 << 16) | (1 << 8)),
                                   (0, 1, 1024, 0, (8 << 16) | (1 << 8)),
                                   (0, 3, 8, 1, 7 << 16)]),
    # arroob: gid indexes a 4-element array with gid up to 15;
    # elements >= 4 hit the null record -> robust zero loads.
    'arroob':       dict(groups=(2, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[(0, 0, 8, 0, (7 << 16) | 0),
                                   (0, 0, 8, 0, (7 << 16) | 1),
                                   (0, 0, 8, 0, (7 << 16) | 2),
                                   (0, 0, 8, 0, (7 << 16) | 3),
                                   (0, 1, 16, 1, 7 << 16)]),
    # ---- §12.3 C/5b image corpus --------------------------------------
    # A binding's 6th element is the image spec (or a function of the
    # case seed returning one): {w,h,fmt,mips,layers,dim,swz,smp}.
    # fmt is the img_fmts device id; dim 0=2D/1=2D-array; swz the
    # packed 4x3b VkComponentSwizzle field (0=identity); smp the
    # sampler parameter dict {mag,min,mm,au,av,aw,bc,minl,maxl,bias}
    # (VkFilter/VkSamplerAddressMode/VkBorderColor codes; lods/bias
    # float).  Descriptor kinds: 1=COMBINED_IMAGE_SAMPLER,
    # 3=STORAGE_IMAGE.  ucls marks SSBO float outs that carry
    # unorm-sampled values (Gate-2 abs tolerance, class 2).
    'texfetch':     dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texfetch_f16: same sampler2D/texelFetch shader as texfetch (the
    # combined sampler is format-agnostic — the descriptor carries the
    # format), but bound to an R16G16B16A16_SFLOAT (device fmt 6)
    # sampled image so OpImageFetch's fp16->fp32 texel decode is seen.
    'texfetch_f16': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=6), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texfetch_rg32f: same format-agnostic sampler2D/texelFetch shader,
    # bound to an R32G32_SFLOAT (device fmt 8) sampled image.  fmt 8 is
    # an *extended* storage format (image2D would need
    # StorageImageExtendedFormats) but sampled images carry no format
    # qualifier, so the dual-channel fp32 texel decode is reachable.
    'texfetch_rg32f': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=8), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texfetch_rgba32f / texfetch_r8unorm / texfetch_rg8unorm: the same
    # format-agnostic sampler2D/texelFetch shader bound to R32G32B32A32_
    # SFLOAT (fmt 9, full fp32), R8_UNORM (fmt 0, 1-byte normalized)
    # and R8G8_UNORM (fmt 1, 2-byte normalized) sampled images — the
    # sub-word/packed texel decode and missing-component defaults.
    'texfetch_rgba32f': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=9), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    'texfetch_r8unorm': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=0), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    'texfetch_rg8unorm': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=1), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texfetch_r32f: same format-agnostic sampler2D/texelFetch shader on
    # an R32_SFLOAT (device fmt 7) sampled image — single-channel fp32
    # texel decode with the float missing-component defaults.
    'texfetch_r32f': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=7), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texfetch_bgra8unorm: same format-agnostic sampler2D/texelFetch
    # shader on a B8G8R8A8_UNORM (device fmt 4) sampled image — the
    # ATTR bgr=1 byte-swizzle decode: storage order B,G,R,A must surface
    # to the shader as R,G,B,A (the only sampled session exercising the
    # bgr path).
    'texfetch_bgra8unorm': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=4), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texfetch_bgra8srgb: same format-agnostic sampler2D/texelFetch shader
    # on a B8G8R8A8_SRGB (device fmt 5) sampled image — the combined
    # ATTR bgr=1 + srgb=1 decode: byte swizzle AND sRGB->linear LUT in
    # one fetch (texsrgb covers fmt 3's srgb-only path).
    'texfetch_bgra8srgb': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=5), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texfetch_swz: same format-agnostic sampler2D/texelFetch shader on
    # an R8G8B8A8_UNORM (device fmt 2) sampled image whose view carries
    # a VkComponentMapping swizzle — the only session exercising the
    # swz decode: out = (src.B, ZERO, src.R, ONE) i.e. R<-B, G<-0,
    # B<-R, A<-1.0 (swz=0x4CD packs the four 3-bit VkComponentSwizzle
    # codes 5,1,3,2 little-endian per component).
    'texfetch_swz': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2, swz=0x4CD), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    'texfetch_mip': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2, mips=2), kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # texlod_lin varies the address mode pair per seed: REPEAT /
    # MIRRORED_REPEAT / CLAMP_TO_EDGE / CLAMP_TO_BORDER (opaque-white
    # and opaque-black borders) all appear across seeds 1..3.
    'texlod_lin':   dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2), kind=1,
                 smp=lambda s: dict(
                     mag=1, min=1,
                     au=(0, 1, 2)[(s - 1) % 3],
                     av=(2, 3, 0)[(s - 1) % 3],
                     bc=(0, 4, 2)[(s - 1) % 3])),
        (0, 1, 32, 1, 7 << 16)]),
    'texlod_mip':   dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2, mips=3), kind=1,
                 smp=dict(mag=1, min=1, mm=1, au=2, av=2,
                          maxl=2.0)),
        (0, 1, 32, 1, 7 << 16)]),
    # tex_unnorm: unnormalizedCoordinates=VK_TRUE on a 4x4 RGBA8 image —
    # texel-space coords, mip0 only.  texN = NEAREST+CLAMP_TO_EDGE,
    # texL = LINEAR+CLAMP_TO_BORDER (both unn=1 -> sampler word0[21] and
    # oracle smpunn); o[0..7]=texN, o[8..15]=texL (64 words).
    'tex_unnorm':   dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2), kind=1,
                 smp=dict(mag=0, min=0, mm=0, au=2, av=2, aw=2,
                          unn=1)),
        img_bind(0, 1, dict(w=4, h=4, fmt=2), kind=1,
                 smp=dict(mag=1, min=1, mm=0, au=3, av=3, aw=2,
                          bc=2, unn=1)),
        (0, 2, 64, 1, 7 << 16)]),
    # tex_bc: NR6 textureCompressionBC — combined image-samplers bound to
    # BC1_RGBA_UNORM(46), BC3_UNORM(50), BC4_UNORM(52), BC5_UNORM(54)
    # and BC1_RGB_SRGB(45) 32x16 (8x4 block) images under NEAREST and
    # LINEAR, plus one texelFetch.  w=32 -> blockcols=8 -> 64B-aligned
    # block pitch equals the natural row (no pad), so the oracle's
    # tight-pack copy reproduces the device layout.  img_init emits the
    # 4x4 BC blocks (_bc_fill) at block pitch; coordinates straddle
    # block edges so LINEAR gathers texels from two blocks.
    'tex_bc':       dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=32, h=16, fmt=46), kind=1,
                 smp=dict(mag=0, min=0, au=2, av=2)),
        img_bind(0, 1, dict(w=32, h=16, fmt=46), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 2, dict(w=32, h=16, fmt=50), kind=1,
                 smp=dict(mag=0, min=0, au=2, av=2)),
        img_bind(0, 3, dict(w=32, h=16, fmt=50), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 4, dict(w=32, h=16, fmt=52), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 5, dict(w=32, h=16, fmt=54), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 6, dict(w=32, h=16, fmt=45), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        (0, 7, 256, 1, 7 << 16)]),
    # tex_bc267: BC2_UNORM(48), BC4_SNORM(53), BC5_SNORM(55),
    # BC6H_UFLOAT(56), BC6H_SFLOAT(57), BC7_UNORM(58) — same 32x16
    # (8x4 block) layout and NEAREST/LINEAR mix as tex_bc, plus one
    # texelFetch on the BC7 LINEAR image.  _bc_fill emits spec-valid
    # mode-3 BC6H and mode-6 BC7 blocks.
    'tex_bc267':    dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=32, h=16, fmt=48), kind=1,
                 smp=dict(mag=0, min=0, au=2, av=2)),
        img_bind(0, 1, dict(w=32, h=16, fmt=48), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 2, dict(w=32, h=16, fmt=53), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 3, dict(w=32, h=16, fmt=55), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 4, dict(w=32, h=16, fmt=56), kind=1,
                 smp=dict(mag=0, min=0, au=2, av=2)),
        img_bind(0, 5, dict(w=32, h=16, fmt=57), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        img_bind(0, 6, dict(w=32, h=16, fmt=58), kind=1,
                 smp=dict(mag=1, min=1, au=2, av=2)),
        (0, 7, 256, 1, 7 << 16)]),
    'imgloadstore': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=2, fmt=9), kind=3),
        img_bind(0, 1, dict(w=4, h=2, fmt=9), kind=3, out=1),
        (0, 2, 32, 1, 7 << 16)]),
    'texarr':       dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=2, h=2, fmt=2, layers=4, dim=1),
                 kind=1),
        (0, 1, 32, 1, 7 << 16)]),
    # imgarr: CTS combined_image_sampler_array analogue — a 4-element
    # COMBINED image-sampler descriptor array at binding 0 (kind=2,
    # idx=0..3); gid/8 selects the element divergently.  Each element is
    # a plain 2D image (dim=0) of a DIFFERENT width on R32G32B32A32_
    # SFLOAT so img_init's w-seeded rng yields distinguishable per-
    # element texels — a wrong dsc_idx read returns another element's
    # data and mismatches.  texelFetch -> OpImageFetch reads the image
    # half only; the sampler half still resolves from the same record.
    'imgarr':       dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=2, idx=0),
        img_bind(0, 0, dict(w=5, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=2, idx=1),
        img_bind(0, 0, dict(w=6, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=2, idx=2),
        img_bind(0, 0, dict(w=7, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=2, idx=3),
        (0, 1, 128, 1, 7 << 16)]),
    # imgarr_smp: CTS sampled_image_array analogue — a 4-element
    # SAMPLED_IMAGE descriptor array (kind=1, texture2D, Unknown fmt)
    # at binding 0, gid/8 indexed; texelFetch needs no sampler.
    'imgarr_smp':  dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=1, idx=0),
        img_bind(0, 0, dict(w=5, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=1, idx=1),
        img_bind(0, 0, dict(w=6, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=1, idx=2),
        img_bind(0, 0, dict(w=7, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=1, idx=3),
        (0, 1, 128, 1, 7 << 16)]),
    # imgarr_st: CTS storage_image_array analogue — a 4-element STORAGE
    # image descriptor array (kind=3, rgba32f) at binding 0, gid/8
    # indexed.  imageLoad reads each element's distinct w-seeded data
    # (read-index proof); imageStore+reload proves write coherence.
    # The dynamic-index imageStore writes every element, so all four
    # are outputs (out=1) — vn_golden's in-only verbatim-init readback
    # would otherwise reject the correct post-store image contents.
    'imgarr_st':   dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=3, idx=0, out=1),
        img_bind(0, 0, dict(w=5, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=3, idx=1, out=1),
        img_bind(0, 0, dict(w=6, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=3, idx=2, out=1),
        img_bind(0, 0, dict(w=7, h=4, fmt=9, mips=1, layers=1, dim=0),
                 kind=3, idx=3, out=1),
        (0, 1, 128, 1, 7 << 16)]),
    # texsrgb: R8G8B8A8_SRGB sample + R8G8B8A8_UNORM (rgba8) store.
    # The store-out words carry packed unorm bytes -> class 3.
    'texsrgb':      dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=2, fmt=3), kind=1),
        img_bind(0, 1, dict(w=4, h=2, fmt=2), kind=3, out=1),
        (0, 2, 32, 1, 7 << 16)]),
    'texquery':     dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         bindings=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2, mips=2), kind=1),
        img_bind(0, 1, dict(w=4, h=2, fmt=10), kind=3),
        (0, 2, 32, 1, 7 << 16)]),
    # ---- §12.3 texel-buffer corpus (Dim=Buffer) ----------------------
    # texbuf: OpImageFetch(95) on textureBuffer -> UNIFORM_TEXEL_BUFFER
    # (kind 4); texbuf_img: OpImageRead(98) on imageBuffer ->
    # STORAGE_TEXEL_BUFFER (kind 5).  groups=(2,1,1) -> i=0..15 with
    # ntex=8 texels covers in-range fetch AND robust-zero OOB in one
    # vector; out buffer = 16 vec4 = 64 words.
    'texbuf':       dict(groups=(2, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        texel_bind(0, 0, 8, 2, kind=4),
        (0, 1, 64, 1, 7 << 16)]),
    'texbuf_img':   dict(groups=(2, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        texel_bind(0, 0, 8, 2, kind=5),
        (0, 1, 64, 1, 7 << 16)]),
    # texbuf_wr: OpImageWrite(99)+OpImageRead(98) on uimageBuffer ->
    # STORAGE_TEXEL_BUFFER (kind 5), Rgba8ui (texdid 15, isint).  out=1
    # on the image binding so .exp captures the post-write buffer memory
    # directly (the imgcopy_rgba8ui/imgatom kind3 precedent); the SSBO
    # carries the per-lane read-back for store->load coherence coverage.
    'texbuf_wr':    dict(groups=(2, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        texel_bind(0, 0, 8, 15, kind=5, out=1),
        (0, 1, 64, 1, 7 << 16)]),
    # texbuf_atom: imageAtomicAdd on uimageBuffer r32ui ->
    # OpImageTexelPointer(60)+OpAtomicIAdd(234), kind5.  ntex=16 =
    # 16 invocations so every lane hits a DISTINCT in-range texel —
    # deterministic per-texel `old` (init value) with no RMW ordering
    # ambiguity; out=1 captures post-add buffer memory.
    'texbuf_atom':  dict(groups=(2, 1, 1), fmt='i', push=0, cf=False,
                         ucls=True,
                         bindings=[
        texel_bind(0, 0, 16, 10, kind=5, out=1),
        (0, 1, 16, 1, 7 << 16)]),
    # texbuf_arr: CTS uniform_texel_buffer_array analogue — a 4-element
    # UNIFORM_TEXEL_BUFFER descriptor array (kind=4, textureBuffer,
    # R32_SFLOAT texdid=7) at binding 0, gid/8 indexed (dsc_idx_q).
    # Distinct ntex per element seeds texel_init's rng differently so a
    # wrong element index returns another element's texels; every ntex
    # >= 8 keeps the i&7 fetch in range.  texelFetch -> OpImageFetch on
    # Dim=Buffer (single linear index).
    'texbuf_arr':   dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[
        texel_bind(0, 0, 8,  7, kind=4, idx=0),
        texel_bind(0, 0, 16, 7, kind=4, idx=1),
        texel_bind(0, 0, 24, 7, kind=4, idx=2),
        texel_bind(0, 0, 32, 7, kind=4, idx=3),
        (0, 1, 128, 1, 7 << 16)]),
    # texbuf_arr_st: CTS storage_texel_buffer_array analogue — a
    # 4-element STORAGE_TEXEL_BUFFER descriptor array (kind=5,
    # imageBuffer r32f) at binding 0, gid/8 indexed (dsc_idx_q).  Each
    # lane hits a unique texel (j=i%8 -> 0..7) so load/store are
    # race-free; distinct ntex seeds texel_init's rng per element.
    # imageLoad reads init (read-index), imageStore writes marker
    # e+0.5, imageLoad reads it back (store-index + store->load
    # coherence).  out=1 captures post-write buffer memory.
    'texbuf_arr_st':dict(groups=(4, 1, 1), fmt='f', push=0, cf=False,
                         bindings=[
        texel_bind(0, 0, 8,  7, kind=5, idx=0, out=1),
        texel_bind(0, 0, 16, 7, kind=5, idx=1, out=1),
        texel_bind(0, 0, 24, 7, kind=5, idx=2, out=1),
        texel_bind(0, 0, 32, 7, kind=5, idx=3, out=1),
        (0, 1, 128, 1, 7 << 16)]),
    # texbuf_query: OpImageQuerySize(104) on Dim=Buffer — textureSize on
    # a textureBuffer (kind4 UNIFORM_TEXEL_BUFFER, ntex=8) and imageSize
    # on an imageBuffer (kind5 STORAGE_TEXEL_BUFFER, ntex=12) both return
    # the single texel count as a scalar int.  Distinct ntex per binding
    # makes a wrong-record/wrong-kind read observable; the result is
    # uniform so all 16 lanes write {texsize,imgsize,0,0}.
    # mut=False: the flippable op is the ob.o[i] SSBO store-offset add —
    # IAdd->ISub sends lane i's uvec4 store to a wrong/aliased slot,
    # undefined cross-lane store order (same class as imgcopy_rgba16f).
    'texbuf_query': dict(groups=(2, 1, 1), fmt='i', push=0, cf=False,
                         mut=False,
                         bindings=[
        texel_bind(0, 0, 8,  2, kind=4),
        texel_bind(0, 1, 12, 2, kind=5),
        (0, 2, 64, 1, 7 << 16)]),
    # ---- G3a-i corpus ------------------------------------------------
    # fn_call: value-param + inout pointer-param helpers, a depth-3
    # chain, and a two-site early return — OpFunctionCall through the
    # wave call stack (CallDepth=8).
    'fn_call':      dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 64, 0), (0, 1, 32, 1)]),
    # atomic_hist: LocalSize 32 → four waves share the Workgroup slab
    # counter; the SSBO histogram/max cells + the per-invocation Or
    # cells are the deterministic RMW targets.  mut=False: a flipped
    # index op would move atomicMax onto a histogram cell shared with
    # atomicAdd, and add/max ordering across waves is not commutative.
    'atomic_hist':  dict(groups=(2, 1, 1), fmt='i', push=0,
                         mut=False,
                         bindings=[(0, 0, 64, 0), (0, 1, 96, 1)]),
    # atomic_cas: order-insensitive CAS bump of cell 0 plus per-lane
    # Exchange/Min/And/Xor cells.
    'atomic_cas':   dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 48, 0), (0, 1, 48, 1)]),
    # bitops: carry/borrow, extended mul, bitfield insert/extract,
    # reverse/count, FindLsb/Msb, any/all/isnan/isinf.
    'bitops':       dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 64, 0), (0, 1, 96, 1)]),
    # packops: pack/unpack round trips (snorm/unorm/half) + Modf /
    # Frexp / Ldexp — the f16 steps pin the RNE converter.
    'packops':      dict(groups=(1, 1, 1), fmt='f', push=0,
                         bindings=[(0, 0, 48, 0), (0, 1, 96, 1)]),
    # dynvec: hand-assembled — OpVectorExtractDynamic/InsertDynamic +
    # OpUndef/OpCopyObject (glslang lowers indexed vectors through
    # Function temporaries instead).
    'dynvec':       dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 32, 0), (0, 1, 32, 1)]),
    # nclamp: hand-assembled — GLSL.std.450 NMin/NMax/NClamp are the
    # NaN-suppressing variants (a NaN operand yields the other
    # operand; NaN only when both NaN); glslang emits the F- forms for
    # GLSL min/max/clamp so this needs nclamp.spvasm.  infn plants NaN
    # in each operand slot plus both-NaN pairs:
    #   a[i%5==0]  b[i%4==1 or i%4==3]  c[i%3==2]
    'nclamp':       dict(groups=(1, 1, 1), fmt='f', push=0,
                         infn=nclamp_in,
                         bindings=[(0, 0, 96, 0), (0, 1, 96, 1)]),
    # fn_divret: callee takes an early `return v` under divergence
    # while sibling lanes are parked at the caller merge — the
    # non-kill variant of the all-dead callee unwind.
    'fn_divret':    dict(groups=(1, 1, 1), fmt='i', push=0,
                         bindings=[(0, 0, 64, 0), (0, 1, 32, 1)]),
    # isnan_isinf: hand-assembled — OpIsNan/OpIsInf operand-width
    # coverage.  9 IEEE special patterns (qNaN/sNaN/±Inf/maxN/minN/±0/
    # min-subnormal) x {f16,f64,f32} x {IsNan,IsInf} = 54 result words
    # per lane x 8 lanes = 432.  Operands arrive as OpBitcast of int
    # constants so each width's raw encoding reaches the opcode
    # unconverted (glslang folds these through arithmetic intrinsics).
    # mut=False: the only flippable sites are SSBO offset/index math.
    'isnan_isinf':  dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False,
                         bindings=[(0, 0, 1, 0), (0, 1, 432, 1)]),
    # s64mem: hand-assembled — scalar-64 (f64/i64/u64) Function-variable
    # round-trip.  Each pattern is OpStore'd into a Function-scope
    # variable then OpLoad'd back: the plain-LSU path that dropped the
    # high word before ls_mw/lsu_nw (CTS float64_isnan_isinf root cause).
    # f64 arms add OpIsNan/OpIsInf; every arm ends in an OpIEqual
    # bit-compare of the loaded bits vs the source uint64 pattern.
    # 9 f64 x3 + 6 i64 + 6 u64 = 39 words/lane x 8 lanes = 312.
    # mut=False: flippable sites are the constant words / index math.
    's64mem':       dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False,
                         bindings=[(0, 0, 1, 0), (0, 1, 312, 1)]),
    # f64conv: CTS float64_isnan_isinf leaf — OpFConvert f32->f64 into a
    # Function variable, OpLoad back, OpIsNan/OpIsInf.  invalue[4] =
    # {qNaN,+Inf,0.0,1.5} f32 bit patterns -> result[4] = {1,1,0,0}.
    # Isolates the FConvert->Function-var->predicate path the s64mem
    # bitcast arms don't cover (CTS reported result=0 on the +Inf arm).
    'f64conv':      dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, infn=f64conv_in,
                         bindings=[(0, 0, 4, 0), (0, 1, 4, 1)]),
    # alu64: hand-assembled (corpus/alu64.spvasm via _gen_alu64.py) —
    # scalar-64 i64/u64/f64 coverage of every g6lc_apu_alu64 opcode:
    # 126/127/128-133 arith, 170-179 int compares, 180-191 fp compares
    # (incl. all 6 unordered), 194-196 shifts (counts <32 and >=32),
    # 197-200 bitwise, plus a 64-bit loop-carried OpPhi and OpSelect.
    # Operands are SSBO uint64 edge patterns (ALU64_POOL) so spirv-opt
    # cannot fold them; lane iv reads POOL[(k+iv)%36].  8 lanes x
    # {36 in, 99 out} uint64 = {576, 1584} words.  cf=True: the loop
    # gives inject_bad_cf a real OpLoopMerge to strip.  mut=False:
    # opcode-flip sites are 32-bit index math, not the 64-bit ALU.
    'alu64':        dict(groups=(1, 1, 1), fmt='i', push=0, cf=True,
                         mut=False, infn=alu64_in,
                         bindings=[(0, 0, 576, 0), (0, 1, 1584, 1)]),
    # atom64: hand-assembled (corpus/atom64.spvasm via _gen_atom64.py) —
    # all fifteen 64-bit integer atomics (OpCapability Int64 +
    # Int64Atomics) on StorageBuffer and Workgroup u64 storage.  The 11
    # commutative ops contend on one shared slot per op per storage
    # class (only the deterministic accumulated value is observed —
    # per-lane returns are arbitration-order dependent); the 4
    # non-commutative ops (Load/Store/Exchange/CAS) use per-lane
    # dedicated slots capturing both old and new.  CAS derives its
    # comparator from the live slot value XOR lane parity -> deterministic
    # hit/miss.  Two OpControlBarriers order the Workgroup init->atomic
    # and atomic->readback phases.  mut=False: the flippable sites are
    # 32-bit index/operand math, not the 64-bit RMW datapath; cf=False:
    # no branches (OpSelect + barriers only).
    'atom64':       dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, infn=atom64_in,
                         bindings=[(0, 0, 256, 0), (0, 1, 560, 1)]),
    # alu64x: hand-assembled (corpus/alu64x.spvasm via _gen_alu64x.py) —
    # the multi-cycle g6lc_apu_alu64 ops: 134/135/137/138/139 int64 div/
    # rem/mod (non-zero divisors, >32-bit quotients, SRem-vs-SMod sign),
    # 136 FP64 div (exact + lavapipe-verified inexact + IEEE specials with
    # NaN canonicalised), and 109-112 float<->int converts across every
    # 64-bit combination (f64<->u64/i64, f64->u32/i32, f32->u64/i64,
    # i64/u64->f64/f32, i32/u32->f64) with in-range operands only.  Three
    # bindings: In64 uint64 bank @binding0, In32 uint32 bank @binding2,
    # Out uint64 @binding1; straight-line code, no control flow.
    # mut=False: flippable sites are 32-bit index/operand math.
    'alu64x':       dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, infn=alu64x_in,
                         bindings=[(0, 0, 848, 0), (0, 2, 136, 0),
                                   (0, 1, 1392, 1)]),
    # ---- TP2 narrow storage (8/16-bit SSBO) --------------------------
    # narrowssbo: scalar-i16 SSBO load -> OpSConvert sign-extend -> i32
    # store, plus i16 store round-trip.  Exercises the packed-element
    # LSU byte-lane extract/place + element strobes at byte offsets 0/2
    # (inb/outb are int16_t[]; outw is int[] widened).  8 invocations x
    # 2 i16 lanes = 16 elements per buffer.
    'narrowssbo':   dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, infn=narrow_in,
                         bindings=[(0, 0, 8, 0), (0, 1, 16, 1),
                                   (0, 2, 8, 1)]),
    # narrowssbo_v: i16vec2 SSBO round-trip — comp*esz stride puts comp1
    # at +2 bytes (not +4); load and store must agree on the packed
    # layout.  8 invocations x 1 i16vec2 = 8 elements per buffer.
    'narrowssbo_v': dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, infn=narrow_in,
                         bindings=[(0, 0, 8, 0), (0, 1, 8, 1)]),
    # narrowubo: i16/i8 members of a read-only UNIFORM buffer — narrow
    # LOAD from SC_UNIFORM widened to i32.  std140 pads both arrays to
    # stride 16, so h[i] sits at byte i*16 and b[i] at 128+i*16; the
    # block is 256B = 64 words (kind 6 = UNIFORM_BUFFER).
    'narrowubo':    dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, infn=narrow_in,
                         bindings=[(0, 0, 64, 0, 6 << 16),
                                   (0, 1, 16, 1)]),
    # narrowpush: i16/i8 members of a push-constant block — narrow LOAD
    # from SC_PUSHCONST through the inline push_q path, widened to i32.
    # Push constants pack tightly (h[4]i16 @0..7, b[8]i8 @8..15) = 4
    # push words; only the Out SSBO is a real binding.
    'narrowpush':   dict(groups=(1, 1, 1), fmt='i', push=4, cf=False,
                         mut=False,
                         bindings=[(0, 0, 16, 1)]),
    # narrowssbo8: scalar-i8 SSBO round-trip — 4 i8 elements per
    # invocation (byte offsets 0..3 of each word lane), esign-extended
    # load + packed store strobes at byte granularity 1.
    'narrowssbo8':  dict(groups=(1, 1, 1), fmt='i', push=0, cf=False,
                         mut=False, infn=narrow_in,
                         bindings=[(0, 0, 8, 0), (0, 1, 32, 1),
                                   (0, 2, 8, 1)]),
    # ---- G3a-ii §7d SFU corpus --------------------------------------
    # One shader per op family; sfu_in feeds domain-spanning inputs
    # incl. specials and SFU_OPS maps every output word to its op
    # index (xnum-13) for the class-4 Gate-2 bound compare.
    'sfu_exp':    dict(groups=(4, 1, 1), fmt='f', push=0,
                       infn=lambda s, bi, w: sfu_in('sfu_exp', bi, w),
                       sfuops={1: SFU_OPS['sfu_exp'] * 32},
                       bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    'sfu_log':    dict(groups=(4, 1, 1), fmt='f', push=0,
                       infn=lambda s, bi, w: sfu_in('sfu_log', bi, w),
                       sfuops={1: SFU_OPS['sfu_log'] * 32},
                       bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    'sfu_pow':    dict(groups=(4, 1, 1), fmt='f', push=0,
                       infn=lambda s, bi, w: sfu_in('sfu_pow', bi, w),
                       sfuops={1: SFU_OPS['sfu_pow'] * 32},
                       bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    'sfu_trig':   dict(groups=(4, 1, 1), fmt='f', push=0,
                       infn=lambda s, bi, w: sfu_in('sfu_trig', bi, w),
                       sfuops={1: SFU_OPS['sfu_trig'] * 32},
                       bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    'sfu_atrig':  dict(groups=(4, 1, 1), fmt='f', push=0,
                       infn=lambda s, bi, w: sfu_in('sfu_atrig', bi, w),
                       sfuops={1: SFU_OPS['sfu_atrig'] * 32},
                       bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    'sfu_hyper':  dict(groups=(4, 1, 1), fmt='f', push=0,
                       infn=lambda s, bi, w: sfu_in('sfu_hyper', bi, w),
                       sfuops={1: SFU_OPS['sfu_hyper'] * 32},
                       bindings=[(0, 0, 256, 0), (0, 1, 256, 1)]),
    # specconst: OpSpecConstant override — .hex keeps the original
    # SpecConstant module so RTL still exercises the spec-block path;
    # spec={constantID: value} folds the module for .exp oracle/model/
    # class (specialize() rewrites OpSpecConstant -> OpConstant).
    'specconst':   dict(groups=(1, 1, 1), fmt='i', push=0, mut=False,
                         bindings=[(0, 0, 4, 1)],
                         spec={0: 41}),
}
SEEDS = [1, 2, 3]

sys.path.insert(0, HERE)
import spirv_scan  # noqa: E402
import spirv_model  # noqa: E402
import sfu_tables  # noqa: E402


CLSMAP = {'i': 0, 'f': 1, 'u': 2, 'p': 3}


def model_run(hexw, bindings, ucls=False, sfuops=None):
    """run spirv_model on a dispatch record; returns
    (robust, model_words_by_out_binding, class_words_by_out_binding,
    the Model).  Raises spirv_scan.Fault if the module can't commit.
    sfuops: per-output-word dict {binding_idx: [opidx, ...]} — encodes
    class 4|(opidx<<8) so the TB compares against APU_SFU_BND_*."""
    m = spirv_model.Model(list(hexw))
    m.run()
    outs = m.outputs()
    cls = m.out_classes()
    mw, cw = [], []
    for i, b in enumerate(bindings):
        st, bd, w, o = b[:4]
        if o:
            mw += outs.get(i, [0] * w)
            cc = list(cls.get(i, ['i'] * w))
            if sfuops and i in sfuops:
                cw += [4 | (op << 8) for op in sfuops[i]]
            else:
                if ucls and not (len(b) > 5):
                    # unorm-sampled floats in the SSBO compare against
                    # lavapipe with the §12.3 1/255-class tolerance
                    cc = ['u' if c == 'f' else c for c in cc]
                cw += [CLSMAP[c] for c in cc]
    return m.robust, mw, cw, m


def words_to_hex(words):
    return ['%08x' % (w & 0xFFFFFFFF) for w in words]


def read_spv(path):
    with open(path, 'rb') as handle:
        data = handle.read()
    return list(struct.unpack('<%dI' % (len(data) // 4), data))


def gen_inputs(desc, seed):
    # one RNG stream per shader, consumed binding-by-binding — the
    # pre-5b vectors depend on this exact stream; image inits get
    # their own rng inside img_init.
    rng = random.Random(seed * 7919 +
                        sum(x[2] for x in desc['bindings']))
    outs = []
    for bi, b in enumerate(desc['bindings']):
        if len(b) > 5:
            sp = img_spec(b[5], seed)
            outs.append(texel_init(sp, seed) if sp.get('texel')
                        else img_init(sp, seed))
            continue
        w = b[2]
        infn = desc.get('infn')
        if infn is not None:
            outs.append(infn(seed, bi, w))
            continue
        if desc['fmt'] == 'f':
            outs.append([struct.unpack('<f', struct.pack(
                '<f', rng.uniform(-64.0, 64.0)))[0]
                for _ in range(w)])
        elif desc['fmt'] == 'i':
            outs.append([rng.randint(0, 0xFFFFFF) for _ in range(w)])
        elif desc['fmt'] == 'z':
            outs.append([0] * w)
        elif desc['fmt'] == 'oob':
            # index permutation: in-range indices are *unique* and
            # restricted to [ninv, w) so dst[idx] stores never collide
            # with the unconditional dst[i] stores (i < ninv) —
            # keeps the OOB store pattern deterministic (no write races)
            ninv = desc['groups'][0] * 8
            pool = list(range(ninv, w))
            rng.shuffle(pool)
            v = []
            k = 0
            for i in range(ninv):
                if i % 3 == 0 and k < len(pool):
                    v.append(pool[k]); k += 1
                else:
                    v.append(rng.randint(w, 0x100000))
            # pad remaining words (beyond dispatch reach) arbitrarily
            v += [rng.randint(0, w - 1) for _ in range(w - len(v))]
            outs.append(v)
    return outs


def pack_floats(vals, fmt):
    if fmt == 'f':
        return [struct.unpack('<I', struct.pack('<f', v))[0]
                for v in vals]
    return [v & 0xFFFFFFFF for v in vals]


def mutate(words):
    """candidate mutation sites: flip a same-typed arithmetic opcode
    (FAdd<->FSub, IAdd<->ISub, FMul<->FDiv).  Returns a list of
    (mutated_words, word_index) in module order; the caller verifies
    observability through the oracle and keeps the first that changes
    the output.  Only words at instruction boundaries qualify — a
    constant/pointer operand word whose low 16 bits happen to match an
    opcode value must never be "mutated" (4a corpus accident)."""
    pairs = {129: 131, 131: 129, 128: 130, 130: 128, 133: 136, 136: 133}
    out = []
    at = 5
    while at < len(words):
        wc = words[at] >> 16
        opc = words[at] & 0xFFFF
        if opc in pairs:
            m = list(words)
            m[at] = (words[at] & 0xFFFF0000) | pairs[opc]
            out.append((m, at))
        at += wc if wc else 1
    if out:
        return out
    # fallback: reroute the last index operand of the first dynamic
    # OpAccessChain to a constant -> every lane reads element 0.
    consts = []
    at = 5
    while at < len(words):
        wc = words[at] >> 16
        if (words[at] & 0xFFFF) == 43 and wc > 2:
            consts.append(words[at + 2])
        at += wc if wc else 1
    if not consts:
        return out
    at = 5
    while at < len(words):
        wc = words[at] >> 16
        if (words[at] & 0xFFFF) == 65 and wc >= 4:
            if words[at + wc - 1] != consts[0]:
                m = list(words)
                m[at + wc - 1] = consts[0]
                out.append((m, at + wc - 1))
        at += wc if wc else 1
    return out


def inject_bad(words):
    """patch the first OpStore's opcode word to OpSin so the commit
    scanner faults with opcode 13 at a deterministic word.  Walks
    instruction boundaries — operand words are never patch sites."""
    at = 5
    while at < len(words):
        wc = words[at] >> 16
        if (words[at] & 0xFFFF) == 62:     # first OpStore
            m = list(words)
            m[at] = (words[at] & 0xFFFF0000) | 13
            return m, at
        at += wc if wc else 1
    # no OpStore: patch the last instruction (OpReturn -> OpSin)
    at = len(words) - 1
    while at > 5:
        if (words[at] >> 16) == 1:
            m = list(words)
            m[at] = (words[at] & 0xFFFF0000) | 13
            return m, at
        at -= 1
    m = list(words)
    m[-1] = (m[-1] & 0xFFFF0000) | 13
    return m, len(m) - 1


def inject_bad_cf(words):
    """4b bad arm: remove a merge instruction (OpSelectionMerge /
    OpLoopMerge) so the following OpBranchConditional / OpSwitch is
    unstructured — the commit rule then faults APU_SH_FAULT_BRANCH.
    Returns (words, fault_code, fault_opcode)."""
    at = 5
    while at < len(words):
        wc = words[at] >> 16
        if not wc:
            break
        opc = words[at] & 0xFFFF
        nxt = at + wc
        if opc in (246, 247) and nxt < len(words) and \
                (words[nxt] & 0xFFFF) in (250, 251):
            m = words[:at] + words[at + wc:]
            try:
                spirv_scan.Scanner(m).scan()
            except spirv_scan.Fault as f:
                if f.code == spirv_scan.FAULT['BRANCH']:
                    return m, f.code, f.opcode
        at += wc
    # no merge to remove (straight-line shader): keep the classic
    # unsupported-opcode arm instead.
    m, _ = inject_bad(words)
    return m, spirv_scan.FAULT['OPCODE'], 13


def push_words(desc, seed):
    """push constants: pushscale {scale,bias} floats; pushwide a 64-word
    deterministic uint pattern exercising the full widened block."""
    n = desc.get('push', 0)
    if not n:
        return []
    if n == 2:
        return [struct.unpack('<I', struct.pack('<f', 1.5 + seed * 0.25))[0],
                struct.unpack('<I', struct.pack('<f', -2.0 + seed))[0]]
    return [((i * 0x01010101) ^ (seed * 0x9E3779B9)) & 0xFFFFFFFF
            for i in range(n)]


def run_oracle(spv_path, desc_json, out_bin):
    env = dict(os.environ)
    env['VK_DRIVER_FILES'] = '/usr/share/vulkan/icd.d/lvp_icd.json'
    r = subprocess.run([ORACLE, spv_path, desc_json, out_bin],
                       env=env, capture_output=True, text=True)
    return r


def _build_hexw(spv_words, desc, inputs, seed, expect_fault, mutated):
    """the .hex dispatch-record image: tag header, optional DispatchBase
    words, module words, 5-word bind entries (+5 image meta words for
    bit24 aux), push words, dynamic-offset section, per-binding init
    words, SENT.  `spv_words` is the only caller-variable section — pass
    the folded module here to model a specialized pipeline while .hex
    keeps the original OpSpecConstant words."""
    push = desc.get('push', 0)
    bindings = desc['bindings']
    # G3b-iii DispatchBase (desc['base'] = {gbx,gby,gz}): flags bit4
    # parks the base group in 3 words between the tag and the module.
    wbase = tuple(desc.get('base', (0, 0, 0)))
    hexw = [len(spv_words), len(bindings), push,
            desc['groups'][0], desc['groups'][1], desc['groups'][2],
            (1 if expect_fault[0] else 0) | (2 if mutated else 0) |
            (0x10 if any(wbase) else 0), 0]
    if any(wbase):
        hexw += list(wbase)
    hexw += spv_words
    # §12.3 F5: 5-word bind entries; aux = {kind[23:16], dyn[8],
    # elem_idx[7:0]} so elements of one descriptor array share a row.
    # §12.3 C/5b: aux bit24 marks an image/sampler bind — 5 meta words
    # (the record's bytes 10..27) follow the entry.
    for i, b in enumerate(bindings):
        st, bd, w, o = b[:4]
        ax = b[4] if len(b) > 4 else 0
        hexw += [st, bd, w * 4, ADDR0 + i * 0x1000, ax]
        if ax & (1 << 24):
            hexw += img_meta(b[5], seed)
    hexw += push_words(desc, seed)
    # dynamic-offset section: n entries {set, ordinal, offset}
    dynl = desc.get('dyn_off', [])
    hexw += [len(dynl)]
    for (s, o2, v) in dynl:
        hexw += [s, o2, v]
    for i in range(len(bindings)):
        hexw += pack_floats(inputs[i], desc['fmt'])
    hexw += SENT
    return hexw


def emit(name, seed, spv_words, desc, inputs, expect_fault=(0, 0),
         mutated=False, oracle_out=None, model_cache=None,
         expect_done=None, model_words=None):
    """writes <name>_<seed>.{hex,exp,desc.json,init bin files}

    The .exp robust field and the trailing MODEL/CLASS sections come
    from spirv_model.py run over THIS case's module words (including
    the mutated module for _mut_0 cases) — Gate 1 is bit-exact for
    every case that commits."""
    base = os.path.join(OUT, '%s_%d' % (name, seed))
    push = desc.get('push', 0)
    bindings = desc['bindings']
    hexw = _build_hexw(spv_words, desc, inputs, seed,
                       expect_fault, mutated)
    open(base + '.hex', 'w', newline='').write('\n'.join(words_to_hex(hexw)) + '\n')

    # model run (skipped for commit-fault modules); model_cache lets
    # the post-oracle re-emit reuse the result.  model_words carries a
    # specialization-folded module: the .hex keeps the original
    # OpSpecConstant words (RTL exercises the spec path) while the model
    # — and the oracle, driven on the folded .spv by the caller — see
    # the specialized result.
    if model_cache is not None:
        mrob, mwords, cwords, _m = model_cache
    elif not expect_fault[0]:
        mhexw = hexw if model_words is None else _build_hexw(
            model_words, desc, inputs, seed, expect_fault, mutated)
        mrob, mwords, cwords, _m = model_run(
            mhexw, bindings, ucls=desc.get('ucls', False),
            sfuops=desc.get('sfuops'))
    else:
        mrob, mwords, cwords, _m = 0, None, None, None
    robust = mrob

    expw = [expect_fault[0], expect_fault[1], robust,
            (0 if expect_fault[0] else 1) if expect_done is None
            else expect_done, len(bindings)]
    for i, b in enumerate(bindings):
        st, bd, w, o = b[:4]
        expw += [bd, w * 4, ADDR0 + i * 0x1000, o]
    if oracle_out is not None:
        off = 0
        for i, b in enumerate(bindings):
            st, bd, w, o = b[:4]
            if o:
                expw += oracle_out[off:off + w]
            off += w
        expw += mwords
        expw += cwords
    elif expect_done == 2:
        # G3a-i runtime-fault arm (CallDepth overflow): the model
        # stops the faulting invocation at the same instruction, so
        # bindings it never stored hold their preload image — Gate-1
        # compares against exactly that.  The oracle section repeats
        # the model words (there is no lavapipe run for a fault arm).
        outs = _m.outputs()
        ocls = _m.out_classes()
        ow = []
        cc = []
        for i, b in enumerate(bindings):
            st, bd, w, o = b[:4]
            if o:
                ow += [v & 0xFFFFFFFF
                       for v in outs.get(
                           i, pack_floats(inputs[i], desc['fmt']))]
                cc += [CLSMAP[c]
                       for c in ocls.get(i, ['i'] * w)]
        expw += ow + ow + cc
    expw += SENT
    open(base + '.exp', 'w', newline='').write('\n'.join(words_to_hex(expw)) + '\n')

    # oracle side inputs — idx/dyn describe the descriptor-array
    # element and dynamic kind; dyn_off is the pDynamicOffsets list.
    descj = {'gx': desc['groups'][0], 'gy': desc['groups'][1],
             'gz': desc['groups'][2], 'bindings': []}
    if push:
        descj['push'] = push_words(desc, seed)
    if desc.get('dyn_off'):
        descj['dyn_off'] = [v for (_s, _o, v) in desc['dyn_off']]
    for i, b in enumerate(bindings):
        st, bd, w, o = b[:4]
        ax = b[4] if len(b) > 4 else 0
        ib = base + '_in%d.bin' % i
        packed = pack_floats(inputs[i], desc['fmt'])
        open(ib, 'wb').write(b''.join(
            struct.pack('<I', v) for v in packed))
        bd_j = {'set': st, 'binding': bd, 'size': w * 4, 'init': ib,
                'idx': ax & 0xFF, 'dyn': (ax >> 8) & 1,
                'kind': (ax >> 16) & 0xFF or 7}
        if ax & (1 << 24):
            # image/sampler record (§12.3 C/5b): flat keys keep the
            # oracle's permissive JSON scanner happy
            sp = img_spec(b[5], seed)
            smp = sp.get('smp') or {}
            bd_j['img'] = 1
            bd_j['imgfmt'] = IMG_VKFMT[sp['fmt'] & 63]
            bd_j['imgw'] = sp['w']
            bd_j['imgh'] = sp['h']
            bd_j['imgmips'] = sp.get('mips', 1)
            bd_j['imglayers'] = sp.get('layers', 1)
            bd_j['imgarr'] = sp.get('dim', 0)
            swz = sp.get('swz', 0)
            for c in range(4):
                bd_j['swz%d' % c] = (swz >> (3 * c)) & 7
            for k in ('mag', 'min', 'mm', 'au', 'av', 'aw', 'bc'):
                bd_j['smp' + k] = smp.get(k, 0)
            # smpunn only rides the desc when set — keeps every
            # normalized sampler's .desc.json byte-identical (the
            # oracle's permissive scanner defaults it to 0).
            if smp.get('unn', 0):
                bd_j['smpunn'] = smp['unn']
            bd_j['smpminl'] = int(round(smp.get('minl', 0.0) * 16))
            bd_j['smpmaxl'] = int(round(smp.get('maxl', 0.0) * 16))
            bd_j['smpbias'] = int(round(smp.get('bias', 0.0) * 16))
        descj['bindings'].append(bd_j)
    open(base + '.desc.json', 'w', newline='').write(json.dumps(descj))
    return base, (mrob, mwords, cwords, _m)


def ulpd(a, b):
    """mirror of the TB's ulpd(): bit-diff as ULP count, NaN==NaN,
    sign-cross = infinity."""
    if a == b:
        return 0
    if (a & 0x7FFFFFFF) == 0 and (b & 0x7FFFFFFF) == 0:
        return 0
    if (a & 0x7F800000) == 0x7F800000 and (a & 0x7FFFFF) != 0 and \
       (b & 0x7F800000) == 0x7F800000 and (b & 0x7FFFFF) != 0:
        return 0
    if (a ^ b) & 0x80000000:
        return 0x7FFFFFFF
    return abs(a - b)


# SFU op-index order (xnum - 13) — mirrors gen_sfu_tables' emission
# of APU_SFU_BND_E20/APU_SFU_BND_ABS.
SFU_OP_ORDER = ('sin', 'cos', 'tan', 'asin', 'acos', 'atan', 'sinh',
                'cosh', 'tanh', 'asinh', 'acosh', 'atanh', 'atan2',
                'pow', 'exp', 'log', 'exp2', 'log2')


def sfu_bound(op):
    """('a', abs) for absolute-error bounds (a positive bound < 1.0),
    else ('u', ulp) — same encoding rule the generator uses for the
    APU_SFU_BND_E20/BND_ABS package arrays."""
    b = sfu_tables.BOUNDS[SFU_OP_ORDER[op]]
    return ('a', b) if 0 < b < 1 else ('u', b)


def oracle_image(owords, mc, desc):
    """Gate-2-aware oracle comparison: the model's full post-dispatch
    buffer image vs lavapipe's dump, with int words bit-exact and
    float words within 2 ULP (the .exp class section's rule).  Returns
    the oracle word list to fold into .exp, or the model image when
    the oracle strays beyond Gate-2 tolerance (e.g. UB descriptor-
    array OOB under lavapipe).  For sfuops-described bindings the
    check is per-word against the op's generated bound and only the
    out-of-bound words fall back to the model image, so lavapipe
    keeps Gate-2 coverage wherever it is inside the budget."""
    bindings = desc['bindings']
    if mc[3] is None:
        return owords
    m = mc[3]
    mfull = []
    off = 0
    for i, b in enumerate(bindings):
        ad = ADDR0 + i * 0x1000
        mfull += [m.mem.get((ad >> 2) + k, 0) for k in range(b[2])]
        off += b[2]
    if len(owords) != len(mfull):
        return mfull
    mcls = m.out_classes()
    ucls = desc.get('ucls', False)
    sfuops = desc.get('sfuops')
    bad = False
    ow = list(owords)
    off = 0
    for i, b in enumerate(bindings):
        st, bd, w, o = b[:4]
        for k in range(w):
            xo = owords[off + k]
            xm = mfull[off + k]
            cls = 'i'
            if o and i in mcls and k < len(mcls[i]):
                cls = mcls[i][k]
            if ucls and len(b) <= 5 and cls == 'f':
                cls = 'u'
            if o and sfuops and i in sfuops and k < len(sfuops[i]):
                kind, bv = sfu_bound(sfuops[i][k])
                if kind == 'a':
                    ok = xo == xm or abs(
                        struct.unpack('<f', struct.pack('<I', xm))[0] -
                        struct.unpack('<f', struct.pack('<I', xo))[0]
                    ) <= bv
                else:
                    ok = ulpd(xm, xo) <= bv
                if not ok:
                    ow[off + k] = xm
            elif cls == 'f':
                if ulpd(xm, xo) > 2:
                    bad = True
            elif cls == 'u':
                if abs(struct.unpack('<f', struct.pack('<I', xm))[0] -
                       struct.unpack('<f', struct.pack('<I', xo))[0]) \
                        > 0.005:
                    bad = True
            elif cls == 'p':
                for bb in range(4):
                    if abs(((xm >> (8 * bb)) & 0xFF) -
                           ((xo >> (8 * bb)) & 0xFF)) > 1:
                        bad = True
            elif xm != xo:
                bad = True
        off += w
    if bad:
        return mfull
    return ow


# ---- G1a graphics wave work (Vertex/Fragment records) ----------------
# A gfx vector carries no descriptor bindings: the dispatch record is
# {count, in_base, out_base, vbase, inst} and the input/output images
# are aperture-resident record batches (layout in g6lc_apu_sh_pkg).
GFXIN = 0x40000        # input-record arena base (aperture byte addr)
GFXOUT = 0x50000       # output-record arena base
GFXBIND = 0x60000      # texture binding base (gfx vectors)
GFX = {
    # 8 vertices: pos@loc0, col@loc1 -> vcol(loc0) + gl_Position
    'vs_passthru': dict(stage=0, count=8, vbase=3, inst=0),
    # io16: storageInputOutput16 — f16/i16/u16 vertex inputs at
    # loc0/1/2 -> f16 output loc0 (roundtrip) + f32 dbg loc1.  The
    # record lanes carry f32/int words; the LSU edge converts.
    'io16':        dict(stage=0, count=8, vbase=3, inst=0),
    # vs_texlod: G3a-ii vertex-stage texture — OpImageSampleExplicitLod
    # Lod=0 (the dEQP texture.*_vertex shape); set0/binding0 combined
    # sampler on a 4x4 colour map, NEAREST/CLAMP.
    'vs_texlod':   dict(stage=0, count=8, vbase=3, inst=0,
                       binds=[img_bind(0, 0, dict(w=4, h=4, fmt=2),
                                       kind=1,
                                       smp=dict(mag=0, min=0, mm=0,
                                                au=2, av=2))]),
    # 16 fragments: FragCoord + vcol(loc0) -> o(loc0)
    'fs_color':    dict(stage=4, count=16, vbase=0, inst=0),
    # fs_bary: fragmentShaderBarycentric — BaryCoordKHR (persp,
    # pv_i*rs) + BaryCoordNoPerspKHR (linear lambda_i) passthrough to
    # loc0/loc1; the +144/+156 FS-in payload words carry per-fragment
    # values that must survive the record round-trip bit-exactly.
    'fs_bary':     dict(stage=4, count=16, vbase=0, inst=0),
    # fs_ubo: fragment colour = a uniform buffer read at set0/binding0
    # (the CTS descriptor_copy.graphics shape — a UBO descriptor feed).
    # kind 6 = UNIFORM buffer; init words carry vec4(1,.5,.25,1) so a
    # broken resolve reads back something other than the bound data.
    'fs_ubo':      dict(stage=4, count=16, vbase=0, inst=0,
                       binds=[(0, 0, 4, 0, 6 << 16,
                               [0x3F800000, 0x3F000000,
                                0x3E800000, 0x3F800000])]),
    # fs_ubo_array: fragment colour = u[1].c of a 2-element UBO
    # descriptor array at binding 0 — the CTS descriptor_copy.graphics
    # shape where the copied descriptor must reach array element 1, not
    # the decoy element 0.  aux = {kind6[23:16], elem_idx[7:0]}; element
    # 0 carries a distinct wrong vec4 so a dsc_idx=0 bug mismatches.
    'fs_ubo_array': dict(stage=4, count=16, vbase=0, inst=0,
                       binds=[(0, 0, 4, 0, (6 << 16) | 0,
                               [0x3F400000, 0x3E000000,
                                0x3D800000, 0x3F800000]),
                              (0, 0, 4, 0, (6 << 16) | 1,
                               [0x3F800000, 0x3F000000,
                                0x3E800000, 0x3F800000])]),
    # fs_texbuf: FS reads a UNIFORM_TEXEL_BUFFER (kind4, Dim=Buffer)
    # via texelFetch -> OpImageFetch.  ntex=16, texdid=7 (R32_SFLOAT);
    # 16 fragments read texels 0..15 (fragcoord.x + y*4) so each gets a
    # distinct seeded texel — the SC_IMAGE/tx_* path for buffer-dim
    # images, distinct from the buffer F5 resolve proven by fs_ubo.
    'fs_texbuf':   dict(stage=4, count=16, vbase=0, inst=0,
                       binds=[texel_bind(0, 0, 16, 7, kind=4)]),
    # fs_img: FS reads a STORAGE_IMAGE (kind3, rgba32f) via imageLoad
    # -> OpImageRead.  4x4 image, fragments tile (fragcoord&3); each
    # reads a distinct seeded texel — exercises kind3 storage-image
    # descriptor resolve + texel fetch in the fragment stage.
    'fs_img':      dict(stage=4, count=16, vbase=0, inst=0,
                       binds=[img_bind(0, 0,
                                       dict(w=4, h=4, fmt=9, mips=1,
                                            layers=1, dim=0),
                                       kind=3)]),
    # 16 fragments in 4 quads: linear loc-0 varyings exercise
    # dFdx/dFdy/fwidth plus the Fine/Coarse forms (vbase.0 fronts)
    'fs_deriv':    dict(stage=4, count=16, vbase=1, inst=0),
    # 16 fragments: vcol.xy texcoords, a 2-mip texture and per-quad
    # uv gradients that select mip 1 in quads 0/2 and mip 0 in 1/3
    'fs_tex_implicit': dict(stage=4, count=16, vbase=1, inst=0,
                           binds=[img_bind(0, 0,
                                           dict(w=4, h=4, fmt=2,
                                                mips=2),
                                           kind=1,
                                           smp=dict(mag=0, min=0,
                                                    mm=0, au=2,
                                                    av=2,
                                                    maxl=2.0))]),
    # fs_smp: separate sampled-image (texture2D, kind2 @binding0) +
    # sampler (kind0 @binding1) fused by OpSampledImage -> the W_TX3
    # separate-sampler record fetch.  CTS descriptor_copy.graphics
    # sampler_*/sampled_image_* analogue — the only corpus shape that
    # exercises a standalone kind0 SAMPLER descriptor record.
    'fs_smp':      dict(stage=4, count=16, vbase=1, inst=0,
                         binds=[
        img_bind(0, 0, dict(w=4, h=4, fmt=2, mips=2), kind=2),
        img_bind(0, 1, dict(w=1, h=1, fmt=0,
                            smp=dict(mag=1, min=1, mm=1, au=2, av=2,
                                     maxl=2.0)), kind=0),
    ]),
    # ---- G3a-i graphics corpus -------------------------------------
    # fs_fncall: the fn_call helper family in an FS (value params,
    # inout pointer param, depth-3 chain, early return).
    'fs_fncall':   dict(stage=4, count=16, vbase=0, inst=0),
    # fs_kill: checkerboard discard on FragCoord — lanes 8..15 of the
    # batch die (x>=8), slot-8 flags mark them.
    'fs_kill':     dict(stage=4, count=16, vbase=0, inst=0),
    # geomops: FaceForward/Reflect/Refract/Determinant/MatrixInverse
    # over the vcol input.
    'geomops':     dict(stage=4, count=16, vbase=0, inst=0),
    # atomic_frag: FS with an SSBO atomic counter + max
    # (fragmentStoresAndAtomics); count stays inside the binding.
    # Lanes 2,5,9,11 are helper invocations (partial-quad fills as
    # rast marks them): their atomic adds are suppressed, their
    # out-records still land.
    'atomic_frag': dict(stage=4, count=16, vbase=0, inst=0,
                       help=(1 << 2) | (1 << 5) | (1 << 9) | (1 << 11),
                       binds=[(0, 0, 8, 1, 7 << 16)]),
    # fs_demote_deriv: odd-x lanes demote then round-trip v through a
    # Function-storage local; dFdxFine(v) in the survivors needs the
    # demoted lane's private store — helper rules keep Function/
    # Private/Output storage live.
    'fs_demote_deriv': dict(stage=4, count=16, vbase=0, inst=0),
    # fs_kill_fn: odd-x lanes call a discarding callee and die while
    # even-x lanes are parked at the caller merge — the all-dead
    # callee frame pop must resume the parked lanes, not finish.
    'fs_kill_fn':  dict(stage=4, count=16, vbase=0, inst=0),
    # ---- G3a-ii §7d texture corpus ----------------------------------
    # fs_tex_shadow: D16_UNORM depth map + compareEnable/LESS_OR_EQUAL
    # LINEAR sampler — dref implicit (89) / explicit (90),
    # proj-dref (93) and dref-gather (97).
    'fs_tex_shadow': dict(stage=4, count=16, vbase=0, inst=0,
                         binds=[img_bind(
                             0, 0, dict(w=4, h=4, fmt=13), kind=1,
                             smp=dict(mag=1, min=1, mm=0, au=2, av=2,
                                      cen=1, cmo=3))]),
    # fs_tex_proj: textureProj implicit (91) / explicit (92) + a plain
    # sample (87) on a colour map.
    'fs_tex_proj':   dict(stage=4, count=16, vbase=0, inst=0,
                         binds=[img_bind(
                             0, 0, dict(w=4, h=4, fmt=2), kind=1,
                             smp=dict(mag=1, min=1, mm=0,
                                      au=2, av=2))]),
    # fs_tex_gather: OpImageGather (96) comp 0/1 + ConstOffset (1,0).
    'fs_tex_gather': dict(stage=4, count=16, vbase=0, inst=0,
                         binds=[img_bind(
                             0, 0, dict(w=4, h=4, fmt=2), kind=1,
                             smp=dict(mag=0, min=0, mm=0,
                                      au=2, av=2))]),
    # fs_tex_qlod: OpImageQueryLod (105) — clamped + unclamped λ on a
    # 4-mip texture.
    'fs_tex_qlod':   dict(stage=4, count=16, vbase=0, inst=0,
                         binds=[img_bind(
                             0, 0, dict(w=4, h=4, fmt=2, mips=4),
                             kind=1,
                             smp=dict(mag=1, min=1, mm=1, au=2, av=2,
                                      maxl=3.0))]),
    # fs_tex_bias: OpImageSampleImplicitLod + Bias image operand
    # (mask 0x1) — per-quad bias flips the mip choice across the
    # λ=0 boundary; the dEQP texture().bias shape.
    'fs_tex_bias':   dict(stage=4, count=16, vbase=1, inst=0,
                         binds=[img_bind(
                             0, 0, dict(w=4, h=4, fmt=2, mips=2),
                             kind=1,
                             smp=dict(mag=0, min=0, mm=1, au=2, av=2,
                                      maxl=2.0))]),
    # fs_tex_array: sampler2DArray implicit LOD — coord.z is the array
    # layer (W_TXC1 F2I), 4 layers on a 2-mip map; the dEQP
    # sampler2darray_fixed_fragment shape.
    'fs_tex_array':  dict(stage=4, count=16, vbase=1, inst=0,
                         binds=[img_bind(
                             0, 0, dict(w=4, h=4, fmt=2, mips=2,
                                        dim=1, layers=4),
                             kind=1,
                             smp=dict(mag=0, min=0, mm=1, au=2, av=2,
                                      maxl=2.0))]),
}
GFX_SEEDS = [1]


def f2b_w(x):
    return struct.unpack('<I', struct.pack('<f', x))[0]


def sg_lane_in(family, seed, bi, w):
    """Per-lane subgroup-reduce inputs.  Output bindings stay zero.
    The bad arm calls gen_inputs with seed 7 — out-of-table seeds fall
    back to seed 1's lane values (the arm faults before inputs matter)."""
    if bi != 0:
        return [0.0] * w if family == 'f32' else [0] * w
    seed = seed if seed in (1, 2, 3) else 1
    f32 = {
        1: [1.0, 2.0, 0.5, 4.0, -1.0, 0.25, 8.0, -0.5],
        2: [2.0, 4.0, 1.0, 8.0, -2.0, 0.5, 16.0, -1.0],
        3: [0.5, 1.0, 0.25, 2.0, -0.5, 0.125, 4.0, -0.25],
    }[seed]
    if family == 'f32':
        return f32
    if family == 'f16':
        return [spirv_model.f32_f16(f2b_w(v)) for v in f32]
    i8 = {
        1: [-1, 2, -3, 4, -5, 6, -7, 8],
        2: [-8, 7, -6, 5, -4, 3, -2, 1],
        3: [-128, 127, -1, 1, -2, 2, 3, -2],
    }
    i16 = {
        1: [-1000, 2000, -3000, 4000, -500, 600, -700, 800],
        2: [-8, 16, -32, 64, -128, 256, -512, 1024],
        3: [-30000, 1000, -2000, 4000, 7, -9, 11, -13],
    }
    src = i8 if family == 'i8' else i16
    return [v & 0xFFFFFFFF for v in src[seed]]


def sg_mask_in(seed, bi, w):
    """Inputs for sg_f32_add_mask.

    Lanes 1 and 2 are the only invocations that reach the reduce, and
    they are 2.0 and 3.0 on every seed.  Lane 0 and lanes 3..7 are
    large enough that folding them cannot produce 5.0.  The output
    binding stays zero until the shader stores.
    """
    if bi != 0:
        return [0.0] * w
    seed = seed if seed in (1, 2, 3) else 1
    lane0 = {1: 100.0, 2: 200.0, 3: 50.0}[seed]
    return [lane0, 2.0, 3.0, 10.0, 10.0, 10.0, 10.0, 10.0]


def gfx_inputs(name, g, seed):
    """deterministic input records — one record per invocation,
    fields at their record-layout offsets (attr/vary strides)."""
    w = []
    if name == 'fs_deriv':
        # loc-0 varying linear inside every 2x2 quad so each lane's
        # derivatives are exact: r -> dx .125, g -> dy .25,
        # b -> dx .0625 + dy .125 (fwidth .1875),
        # a -> dx .5 + dy .25 for the Fine/Coarse terms (q adds a
        # per-quad base so the quads differ)
        for i in range(g['count']):
            lx, ly, q = i & 1, (i >> 1) & 1, i >> 2
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.125 * lx + 0.5 * q + 0.03125)
            rec[5] = f2b_w(0.25 * ly + 0.125 * q)
            rec[6] = f2b_w(0.0625 * lx + 0.125 * ly)
            rec[7] = f2b_w(0.5 * lx + 0.25 * ly + 0.03125 * q)
            w += rec
        return w
    if name == 'fs_tex_implicit' or name == 'fs_smp':
        # vcol.xy texcoords: quad 0 dx-only 0.5 px^-1, quad 1 a mild
        # 0.125, quad 2 dy-only 0.5, quad 3 mild in both — a 4x4
        # mip-0 texture puts quads 0/2 at lambda=+1 (mip 1) and
        # quads 1/3 at lambda=-1 (mip 0).  fs_smp reuses the spread:
        # implicit-LOD needs per-quad derivative variation.
        for i in range(g['count']):
            lx, ly, q = i & 1, (i >> 1) & 1, i >> 2
            du = (0.5, 0.125, 0.0, 0.0625)[q]
            dv = (0.0, 0.0, 0.5, 0.125)[q]
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.25 + lx * du)
            rec[5] = f2b_w(0.25 + ly * dv + (0.25 if q == 2 else 0.0))
            w += rec
        return w
    if name == 'fs_tex_shadow':
        # vcol = {u, v, dref, proj-divisor}: uv across the 4x4 D16
        # depth map, ref sweeping 0..1 so the LESS_OR_EQUAL PCF mixes
        # pass/fail, divisor varies the projected lookup.
        for i in range(g['count']):
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.08 + (i % 4) * 0.22)
            rec[5] = f2b_w(0.08 + ((i // 4) % 4) * 0.22)
            rec[6] = f2b_w(0.1 + (i * 0.37) % 0.9)
            rec[7] = f2b_w(1.0 + (i % 3) * 0.5)
            w += rec
        return w
    if name == 'fs_tex_proj':
        # vcol = {u_num, v_num, divisor}: divisors {0.5,1,2,4} give
        # effective uvs inside/outside [0,1] (CLAMP_TO_EDGE).
        for i in range(g['count']):
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.25 + (i % 4) * 0.5)
            rec[5] = f2b_w(0.20 + ((i // 4) % 4) * 0.3)
            rec[6] = f2b_w((0.5, 1.0, 2.0, 4.0)[i % 4])
            w += rec
        return w
    if name == 'fs_tex_gather':
        # vcol.xy = uv spread over the 4x4 colour map.
        for i in range(g['count']):
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.1 + (i * 0.23) % 0.85)
            rec[5] = f2b_w(0.1 + (i * 0.31) % 0.85)
            w += rec
        return w
    if name in ('fs_tex_bias', 'fs_tex_array'):
        # fs_tex_implicit's per-quad λ spread (quads 0/2 mip1, 1/3
        # mip0).  vcol.z: for _bias the Bias operand {-1.5,+1.5,-1.5,
        # +1.0} flips every quad's mip choice; for _array the layer
        # index 0..3 (one per quad).
        for i in range(g['count']):
            lx, ly, q = i & 1, (i >> 1) & 1, i >> 2
            du = (0.5, 0.125, 0.0, 0.0625)[q]
            dv = (0.0, 0.0, 0.5, 0.125)[q]
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.25 + lx * du)
            rec[5] = f2b_w(0.25 + ly * dv + (0.25 if q == 2 else 0.0))
            rec[6] = f2b_w((-1.5, 1.5, -1.5, 1.0)[q]
                           if name == 'fs_tex_bias' else float(q))
            w += rec
        return w
    if name == 'fs_tex_qlod':
        # like fs_tex_implicit: per-quad derivative magnitudes so the
        # lambda spread covers several mips of the 4-mip map.
        for i in range(g['count']):
            lx, ly, q = i & 1, (i >> 1) & 1, i >> 2
            du = (0.75, 0.25, 0.0, 0.125)[q]
            dv = (0.0, 0.0, 0.75, 0.25)[q]
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.25 + lx * du)
            rec[5] = f2b_w(0.25 + ly * dv + (0.25 if q == 2 else 0.0))
            w += rec
        return w
    if name == 'io16':
        # VS input (ATTR_STRIDE): a@loc0=f16 word0, b@loc1=i16 word4,
        # c@loc2=u16 word8 (16B slots).  a gets fp16-exact f32 values so
        # the f16 load+store roundtrip is clean; b/c get signed/unsigned
        # 16-bit values already widened to i32 lanes (the fetch form).
        for i in range(g['count']):
            rec = [0] * (spirv_model.ATTR_STRIDE // 4)
            rec[0] = f2b_w(0.5 + 0.125 * i)          # a: f16
            rec[4] = (i * 700 - 2450) & 0xFFFFFFFF  # b: i16 sext-i32
            rec[8] = (i * 5000 + 100) & 0xFFFF      # c: u16 zext-u32
            rec[32] = g['vbase'] + i
            rec[33] = g['inst']
            w += rec
        return w
    if g['stage'] == 0:
        # VS input (ATTR_STRIDE 144 B): pos vec2 @loc0, col vec4 @loc1,
        # slot 8 = {VertexIndex, InstanceIndex, 0, 0} (G2a — the
        # builtin path reads it; vbase/inst stay in the vector header
        # only for the compat f_bi path)
        for i in range(g['count']):
            rec = [0] * (spirv_model.ATTR_STRIDE // 4)
            rec[0] = f2b_w(0.25 * i - 1.0)
            rec[1] = f2b_w(1.0 - 0.125 * i)
            rec[4] = f2b_w(0.0625 * i)
            rec[5] = f2b_w(1.0 - 0.03125 * i)
            rec[6] = f2b_w(0.25)
            rec[7] = f2b_w(1.0)
            rec[32] = g['vbase'] + i
            rec[33] = g['inst']
            w += rec
    else:
        # FS input (FSIN_STRIDE 176 B): FragCoord @0, vcol @loc0(+16),
        # barycentric payload @+144 (words 36..41), PointCoord @+168
        # (words 42..43; unused in unit vectors -> zero)
        for i in range(g['count']):
            rec = [0] * (spirv_model.FSIN_STRIDE // 4)
            rec[0] = f2b_w(i + 0.5)          # pixel-center x
            rec[1] = f2b_w(0.5)
            rec[2] = f2b_w(0.0)
            rec[3] = f2b_w(1.0)
            rec[4] = f2b_w(0.03125 * i)
            rec[5] = f2b_w(0.5)
            rec[6] = f2b_w(0.75 - 0.03125 * i)
            rec[7] = f2b_w(1.0)
            if name == 'fs_bary':
                # payload: persp {pv_i*rs} @w36..38, nopersp {lambda_i}
                # @w39..41 — distinct per fragment and mutually
                # different so a swapped/misordered delivery mismatches.
                # Values stay in [0,1] and sum to ~1 like real weights.
                px = 0.25 + 0.03125 * (i % 8)
                py = 0.25 + 0.0625 * ((i // 8) % 2)
                pz = 1.0 - px - py
                nx = 0.4 + 0.01 * i
                ny = 0.1 + 0.015 * i
                nz = 1.0 - nx - ny
                rec[36] = f2b_w(px)
                rec[37] = f2b_w(py)
                rec[38] = f2b_w(pz)
                rec[39] = f2b_w(nx)
                rec[40] = f2b_w(ny)
                rec[41] = f2b_w(nz)
            if name in ('fs_ordered', 'fs_interlock'):
                rec[0] = f2b_w((i & 1) + 0.5)
                rec[1] = f2b_w(((i >> 1) & 1) + 0.5)
            w += rec
    return w


def emit_gfx(name, seed, spv_words, g, oracle=None):
    """graphics wave-work vector — the .hex appends a gfx section
    (gated by flags bit2): {stage,count,in_base,out_base,vbase,inst,
    n_in} + input-record words.  The .exp appends {n_out,out_base} +
    model words + class words; no lavapipe oracle for VS/FS.
    g['binds'] adds descriptor bindings + their data blocks before
    the gfx section (same layout as the compute corpus)."""
    base = os.path.join(OUT, '%s_%d' % (name, seed))
    binds = g.get('binds', [])
    in_words = gfx_inputs(name, g, seed)
    hexw = [len(spv_words), len(binds), 0, 0, 0, 0, 4 | (32 if g.get('ordered') else 0), 0]
    hexw += spv_words
    for i, b in enumerate(binds):
        st, bd, w, o = b[:4]
        ax = b[4] if len(b) > 4 else 0
        hexw += [st, bd, w * 4, GFXBIND + i * 0x1000, ax]
        if ax & (1 << 24):
            hexw += img_meta(b[5], seed)
    hexw += [0]                        # dynamic-offset section: empty
    for i, b in enumerate(binds):
        if len(b) > 5 and isinstance(b[5], (list, tuple)):
            # explicit init words for a buffer bind (b[5] is a word list)
            iw = [w & 0xFFFFFFFF for w in b[5]]
            hexw += iw[:b[2]] + [0] * max(0, b[2] - len(iw))
        elif len(b) > 5:
            sp = img_spec(b[5], seed)
            # §12.3 texel-buffer binds (kind 4/5, spec['texel']) carry a
            # linear texel array via texel_init, not an image via img_init
            hexw += texel_init(sp, seed) if sp.get('texel') \
                else img_init(sp, seed)
        else:
            hexw += [0] * b[2]
    hexw += [g['stage'], g['count'], GFXIN, GFXOUT,
             g['vbase'], g['inst'], len(in_words)]
    hexw += in_words
    # G3a-i: per-record helper-lane mask {lo, hi} — FS waves read it
    # from dispatch imm[6:7] (quads rasterized from degenerate
    # coverage mark helper lanes here)
    hlp = g.get('help', 0)
    hexw += [hlp & 0xFFFFFFFF, (hlp >> 32) & 0xFFFFFFFF]
    hexw += SENT
    open(base + '.hex', 'w', newline='').write('\n'.join(words_to_hex(hexw)) + '\n')

    m = spirv_model.Model(list(hexw), ordered_quads=g.get('interlock', False))
    m.run()
    ow, oc = m.gfx_outputs()
    if m.fault:
        raise ValueError((name, seed, m.fault))
    outputs = [(i, b) for i, b in enumerate(binds) if b[3]]
    expw = [0, 0, m.robust, 1, len(outputs)]
    actual = []
    for i, b in outputs:
        address = GFXBIND + i * 0x1000
        expw += [b[1], b[2] * 4, address, 1]
        actual.extend(m.mread(address + 4 * j) for j in range(b[2]))
    if oracle is not None and actual != oracle:
        raise ValueError((name, seed, actual, oracle))
    if outputs:
        if oracle is None:
            raise ValueError(f'{name}: missing independent SSBO oracle')
        expw += oracle + actual + [0] * len(actual)
    expw += [len(ow), GFXOUT]
    expw += ow
    expw += [CLSMAP[c] for c in oc]
    expw += SENT
    open(base + '.exp', 'w', newline='').write('\n'.join(words_to_hex(expw)) + '\n')

    descj = {'stage': g['stage'], 'count': g['count'],
             'in_base': GFXIN, 'out_base': GFXOUT,
             'vbase': g['vbase'], 'inst': g['inst'],
             'in_bytes': b''.join(
                 struct.pack('<I', w) for w in in_words).hex()}
    open(base + '.desc.json', 'w', newline='').write(json.dumps(descj))
    return base


def gfx_main():
    """`shader_vectors.py gfx` — (re)generate only the G1a graphics
    vectors; the compute corpus' oracle-backed .exp files are not
    touched."""
    os.makedirs(OUT, exist_ok=True)
    summary = []
    for name in sorted(GFX):
        g = GFX[name]
        spv = os.path.join(CORPUS, name + '.spv')
        words = read_spv(spv)
        sc = spirv_scan.Scanner(words)
        try:
            sc.scan()
        except spirv_scan.Fault as f:
            print('%s: COMMIT FAULT %s opcode=%d word=%d — FIX CORPUS' %
                  (name, spirv_scan.FAULT_NAME[f.code], f.opcode,
                   f.word))
            return 1
        sc.emit_tab(os.path.join(OUT, name + '.tab'))
        for seed in GFX_SEEDS:
            oracle = None
            if name == 'atomic_frag':
                live = [i for i in range(g['count']) if not (g['help'] >> i) & 1]
                oracle = [len(live), max(live) * 255 // 32] + [0] * 6
            summary.append(emit_gfx(name, seed, words, g, oracle))
    print('wrote %d gfx cases to %s' % (len(summary), OUT))
    return 0


ORACLE = os.environ.get('ORACLE', '/tmp/g6lc-vk-oracle')


def build_oracle():
    src = os.path.join(HERE, 'vk_compute_oracle.c')
    if os.path.exists(ORACLE) and \
       os.path.getmtime(ORACLE) > os.path.getmtime(src):
        return True
    r = subprocess.run(['gcc', '-O2', '-o', ORACLE, src, '-lvulkan'],
                       capture_output=True, text=True)
    if r.returncode != 0:
        print('oracle build failed:', r.stderr)
        return False
    return True


def _spec_entries(spec):
    """desc['spec'] = {constantID: value} -> specialize() entries.
    An int value becomes a 4-byte little-endian override (a 32-bit spec
    constant such as `const uint`); a bytes value is used verbatim for
    1/2/4-byte overrides matching the constant's width."""
    out = []
    for cid, val in spec.items():
        if isinstance(val, (bytes, bytearray)):
            out.append((cid, bytes(val)))
        else:
            out.append((cid, int(val).to_bytes(4, 'little')))
    return out


def check_opt():
    """Drift-check the shwave `_opt` vector invariant.

    tb_g6lc_apu_shwave.sv runs `{name}_opt_{1..3}` for every names[]
    entry NOT in its opt-skip list, with no file-existence guard —
    wbuf/ebuf clear to '0 before $readmemh, so a missing vector reads
    an empty module and fails the unopt==opt bit-exact compare.  Every
    non-skipped names[] entry therefore needs corpus/<n>_opt.spv plus
    sh_vectors/<n>_opt_{1,2,3}.{hex,exp} and <n>_opt.tab.  Returns 1 on
    any gap so the failure surfaces at generation time, not on a leaf.
    """
    tb = os.path.join(os.path.dirname(OUT), 'tb_g6lc_apu_shwave.sv')
    src = re.sub(r'//[^\n]*', '', open(tb).read())
    # names[] literal: `string names [N] = '{...}';`
    i = src.find('string names [')
    j = src.find("= '{", i)
    k = src.find('};', j)
    # opt-skip: the is_opt=1 section's `if (names[i] == ...) continue;`
    oi = src.find('is_opt = 1;')
    b = src.find('if (names[i]', oi)
    e = src.find('continue;', b)
    if min(i, j, k, oi, b, e) < 0:
        print('shwave _opt invariant: could not parse %s — bench '
              'structure changed?' % os.path.basename(tb))
        return 1
    names = re.findall(r'"([^"]+)"', src[j:k])
    skip = set(re.findall(r'names\[i\] == "([^"]+)"', src[b:e]))
    need = [n for n in names if n not in skip]
    bad = []
    present = set(os.listdir(OUT))
    directed = re.search(r"string directed_names \[(\d+)\] = '\{([^}]+)\}", src)
    if not directed:
        raise ValueError('missing directed wave vector catalog')
    directed_names = re.findall(r'"([^"]+)"', directed[2])
    if len(directed_names) != int(directed[1]):
        bad.append('directed wave vector catalog length mismatch')
    for n in names + directed_names:
        for seed in SEEDS:
            for ext in ('hex', 'exp'):
                file = f'{n}_{seed}.{ext}'
                if file not in present:
                    bad.append(f'{n}: missing {file}')
    for n in need:
        if not os.path.exists(os.path.join(CORPUS, n + '_opt.spv')):
            bad.append('%s: missing corpus/%s_opt.spv' % (n, n))
        for s in SEEDS:
            for ext in ('.hex', '.exp'):
                p = os.path.join(OUT, '%s_opt_%d%s' % (n, s, ext))
                if not os.path.exists(p):
                    bad.append('%s: missing %s' % (n, os.path.basename(p)))
        if not os.path.exists(os.path.join(OUT, n + '_opt.tab')):
            bad.append('%s: missing %s_opt.tab' % (n, n))
    if bad:
        print('shwave _opt invariant: %d gap(s)' % len(bad))
        for b_ in bad:
            print('  ' + b_)
        return 1
    print('shwave _opt invariant: %d names[], %d opt-skipped, %d need '
          '_opt — all present' % (len(names), len(skip), len(need)))
    return 0


def main():
    os.makedirs(OUT, exist_ok=True)
    oracle_ok = build_oracle()
    summary = []
    for name in sorted(DESC):
        desc = DESC[name]
        spv = os.path.join(CORPUS, name + '.spv')
        words = read_spv(spv)
        # specialization override: .hex keeps the ORIGINAL module so RTL
        # exercises the spec-block path; .exp oracle/model/class are
        # generated from the specialize()-folded module.  fspv is the
        # folded .spv the lavapipe oracle runs.
        fwords = fspv = None
        if desc.get('spec'):
            fwords = specialize(list(words), _spec_entries(desc['spec']))
            # folded .spv is an oracle input only — keep it in temp so
            # the sh_vectors dir carries just the committed artifacts.
            fd, fspv = tempfile.mkstemp(suffix='.spv', prefix=name + '_')
            os.close(fd)
            open(fspv, 'wb').write(b''.join(
                struct.pack('<I', w & 0xFFFFFFFF) for w in fwords))
        # scanner self-check: the corpus must commit
        sc = spirv_scan.Scanner(words)
        try:
            sc.scan()
        except spirv_scan.Fault as f:
            print('%s: COMMIT FAULT %s opcode=%d word=%d — FIX CORPUS' %
                  (name, spirv_scan.FAULT_NAME[f.code], f.opcode,
                   f.word))
            return 1
        sc.emit_tab(os.path.join(OUT, name + '.tab'))
        for seed in SEEDS:
            inputs = gen_inputs(desc, seed)
            base, mc = emit(name, seed, words, desc, inputs,
                            model_words=fwords)
            summary.append(base)
            if oracle_ok:
                out_bin = base + '.out.bin'
                r = run_oracle(fspv or spv, base + '.desc.json',
                               out_bin)
                if r.returncode != 0:
                    # oracle cannot run this module (e.g. lavapipe
                    # rejects OpVectorExtractDynamic): keep Gate-1
                    # coverage by folding the model image in.
                    print('%s_%d: oracle failed: %s — ORACLE section '
                          'carries model words' %
                          (name, seed, r.stderr.strip()))
                    emit(name, seed, words, desc, inputs,
                         oracle_out=oracle_image(mc[1], mc, desc),
                         model_cache=mc)
                    continue
                data = open(out_bin, 'rb').read()
                owords = list(struct.unpack('<%dI' % (len(data) // 4),
                                            data))
                o2 = oracle_image(owords, mc, desc)
                if o2 != owords:
                    print('%s_%d: oracle beyond Gate-2 tolerance — '
                          'ORACLE section carries model words'
                          % (name, seed))
                # fold oracle output into the .exp (model cached)
                emit(name, seed, words, desc, inputs,
                     oracle_out=o2, model_cache=mc)
        # mutated module (seed 0): commits fine but the output must
        # DIFFER from the unmutated oracle output at identical inputs.
        # .exp carries the UNMUTATED oracle words; the TB asserts
        # not-all-equal for output bindings.  The generator verifies
        # the mutation is observable through lavapipe.  Shaders with
        # cross-bin atomics are opted out: an arithmetic mutation can
        # move a second atomic onto another atomic's cell, and
        # max/add vs add/max order is not commutative — the mutant is
        # then not bit-reproducible against the sequential model.
        muts = mutate(words) if desc.get('mut', True) else []
        mwords = None
        if muts:
            inputs = gen_inputs(desc, 7)
            base = None
            for mwords_c, at_c in muts:
                base, mc = emit(name + '_mut', 0, mwords_c, desc,
                                inputs, mutated=True)
                if not oracle_ok:
                    mwords = mwords_c
                    break
                mspv = base + '.spv'
                open(mspv, 'wb').write(b''.join(
                    struct.pack('<I', w) for w in mwords_c))
                ru = run_oracle(spv, base + '.desc.json',
                                base + '.uout.bin')
                rm = run_oracle(mspv, base + '.desc.json',
                                base + '.out.bin')
                if ru.returncode == 0 and rm.returncode == 0:
                    u = open(base + '.uout.bin', 'rb').read()
                    m = open(base + '.out.bin', 'rb').read()
                    if u != m:
                        owords = list(struct.unpack(
                            '<%dI' % (len(u) // 4), u))
                        # The TB's "must differ" check runs RTL vs the
                        # unmutated oracle words — a mutation that is
                        # oracle-visible but model-invisible (e.g. an
                        # index flip that lands on equal-valued shared
                        # cells under our wave order) can never trip
                        # it; screen it out here.
                        if mc[1] == owords:
                            continue
                        mwords = mwords_c
                        # .exp oracle section = UNMUTATED lavapipe
                        # words (TB asserts "differs"); model section
                        # = the mutant's own model output.
                        emit(name + '_mut', 0, mwords_c, desc, inputs,
                             mutated=True, oracle_out=owords,
                             model_cache=mc)
                        break
                else:
                    continue
            if mwords is None:
                print('%s_mut: no observable mutation — skipped' % name)
            summary.append(base)
        # bad module (seed 0): cf shaders drop a merge instruction so
        # a conditional branch is unstructured -> commit BRANCH fault;
        # straight-line shaders keep the unsupported-opcode arm.
        if desc.get('cf'):
            bwords, fcode, fopc = inject_bad_cf(words)
        else:
            bwords, _ = inject_bad(words)
            fcode, fopc = spirv_scan.FAULT['OPCODE'], 13
        inputs = gen_inputs(desc, 7)
        base, _mc = emit(name + '_bad', 0, bwords, desc, inputs,
                         expect_fault=(fcode, fopc))
        summary.append(base)
    # ---- 4b-opt pass: spirv-opt -O builds ---------------------------
    # For every corpus shader that has an optimized twin
    # (corpus/<name>_opt.spv, produced by `spirv-opt -O`), emit
    # <name>_opt_{1..3} vectors reusing the base shader's DESC —
    # gen_inputs is a pure function of (desc, seed), so the optimized
    # build receives bit-identical inputs and the TB can assert
    # unoptimized-RTL == optimized-RTL bit-exact.  No mut/bad arms.
    for name in sorted(DESC):
        desc = DESC[name]
        ospv = os.path.join(CORPUS, name + '_opt.spv')
        if not os.path.exists(ospv):
            continue
        words = read_spv(ospv)
        sc = spirv_scan.Scanner(words)
        try:
            sc.scan()
        except spirv_scan.Fault as f:
            print('%s_opt: COMMIT FAULT %s opcode=%d word=%d — optimizer '
                  'emitted an out-of-subset opcode' %
                  (name, spirv_scan.FAULT_NAME[f.code], f.opcode, f.word))
            return 1
        sc.emit_tab(os.path.join(OUT, name + '_opt.tab'))
        for seed in SEEDS:
            inputs = gen_inputs(desc, seed)
            base, mc = emit(name + '_opt', seed, words, desc, inputs)
            summary.append(base)
            if oracle_ok:
                out_bin = base + '.out.bin'
                r = run_oracle(ospv, base + '.desc.json', out_bin)
                if r.returncode != 0:
                    print('%s_opt_%d: oracle failed: %s — ORACLE '
                          'section carries model words' %
                          (name, seed, r.stderr.strip()))
                    emit(name + '_opt', seed, words, desc, inputs,
                         oracle_out=oracle_image(mc[1], mc, desc),
                         model_cache=mc)
                    continue
                data = open(out_bin, 'rb').read()
                owords = list(struct.unpack('<%dI' % (len(data) // 4),
                                            data))
                o2 = oracle_image(owords, mc, desc)
                if o2 != owords:
                    print('%s_opt_%d: oracle beyond Gate-2 tolerance — '
                          'ORACLE section carries model words'
                          % (name, seed))
                emit(name + '_opt', seed, words, desc, inputs,
                     oracle_out=o2, model_cache=mc)
    # ---- G3a-i: CallDepth overflow arm -------------------------------
    # fn_deep's static depth-10 chain exceeds the wave call stack
    # (CallDepth=8): every wave faults at the same OpFunctionCall
    # before any store, so the out binding keeps its preload image.
    # Single vector — no mut/bad/seed arms.
    deep_desc = dict(groups=(1, 1, 1), fmt='i', push=0,
                     bindings=[(0, 0, 64, 0), (0, 1, 32, 1)])
    deep_words = read_spv(os.path.join(CORPUS, 'fn_deep.spv'))
    spirv_scan.Scanner(deep_words).scan()
    base, _ = emit('fn_deep', 0, deep_words, deep_desc,
                   gen_inputs(deep_desc, 7), expect_done=2)
    summary.append(base)
    # C1 smoke: a zero-dimension dispatch must retire DONE_OK with no
    # waves issued and no stores — the zeroed output preload returns
    # untouched.  oracle_out folds the preload image directly (no
    # lavapipe run needed: nothing executes).
    zero_desc = dict(groups=(0, 2, 3), fmt='z', push=0,
                     bindings=[(0, 0, 64, 0), (0, 1, 32, 1)])
    zero_words = read_spv(os.path.join(CORPUS, 'fn_deep.spv'))
    spirv_scan.Scanner(zero_words).scan()
    base, _ = emit('zerodim', 0, zero_words, zero_desc,
                   gen_inputs(zero_desc, 7), expect_done=1,
                   oracle_out=[0] * 96)
    summary.append(base)
    # G3b-iii DispatchBase: base group {3,5,2} must offset
    # WorkgroupId and GlobalInvocationId.  lavapipe's oracle path
    # issues a plain vkCmdDispatch (no vkCmdDispatchBase), so the
    # ORACLE section folds the model image — Gate 1 carries the
    # check.
    db_desc = dict(groups=(2, 2, 1), fmt='z', push=0,
                   base=(3, 5, 2),
                   bindings=[(0, 0, 128, 1)])
    db_words = read_spv(os.path.join(CORPUS, 'dbase.spv'))
    spirv_scan.Scanner(db_words).scan()
    bbase, mc = emit('dispbase', 0, db_words, db_desc,
                     gen_inputs(db_desc, 7))
    emit('dispbase', 0, db_words, db_desc, gen_inputs(db_desc, 7),
         oracle_out=oracle_image(mc[1], mc, db_desc), model_cache=mc)
    summary.append(bbase)
    print('wrote %d cases to %s' % (len(summary), OUT))
    return 0


if __name__ == '__main__':
    if len(sys.argv) > 1 and sys.argv[1] == 'gfx':
        sys.exit(gfx_main())
    if len(sys.argv) > 1 and sys.argv[1] == '--check':
        sys.exit(check_opt())
    sys.exit(main())
