#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
"""Python mirror of corev_apu/apu/g6lc_apu_bc_dec.sv (NR6
'textureCompressionBC').  Bit-exact: every shift-add reciprocal and
endpoint/weight expansion reproduces the RTL cones so spirv_model and
the shwave RTL agree to maxulp=0.

Device image-format ids 44..59 are the BC1..BC7 families
(img_fmts.NAMES).  APU_VN_IMG_BC_CODEC[fmt] selects the decode family:
  0 BC1_RGB   1 BC1_RGBA   2 BC2   3 BC3   4/5 BC4 (unorm/snorm)
  6/7 BC5     8/9 BC6H     10 BC7 — codec bit0 is the signed flag on the
  paired families (BC4/5 snorm, BC6H signed).

blk is the 128-bit block as a little-endian int (blk[7:0] = byte 0);
8-byte blocks (BC1/BC4) leave the upper 64 bits zero, matching the RTL
where only blk_i[63:0] feeds those families."""

# APU_VN_IMG_BC_CODEC[0:63] — indices 44..59 carry the BC codecs.
BC_CODEC = ([0] * 44 + [0, 0, 1, 1, 2, 2, 3, 3,
                       4, 5, 6, 7, 8, 9, 10, 10] + [0] * 4)


def is_bc(fmt):
    """APU_VN_IMG_IS_BC[f[5:0]] with f[7:6]==2'b00 — device ids 44..59."""
    return (fmt & 0xC0) == 0 and 44 <= (fmt & 0x3F) <= 59


def _exp5(v):
    """5->8 bit channel expand: {v, v[4:2]} == (v<<3)|(v>>2)."""
    return ((v << 3) | (v >> 2)) & 0xFF


def _exp6(v):
    """6->8 bit channel expand: {v, v[5:4]} == (v<<2)|(v>>4)."""
    return ((v << 2) | (v >> 4)) & 0xFF


def _div3(x):
    """div3_exact — (683*x + 1024) >> 11, exact /3 over [0..765]."""
    return ((683 * x + 1024) >> 11) & 0xFF


def _div7(x):
    """div7_exact — (1170*x + 4096) >> 13, exact /7 over [0..1785]."""
    return ((1170 * x + 4096) >> 13) & 0xFF


def _div5(x):
    """div5_exact — (819*x + 2048) >> 12, exact /5 over [0..1275]."""
    return ((819 * x + 2048) >> 12) & 0xFF


def _scale_w(v, w):
    """scale_w — constant-weight narrow shift-add v*w for w in 1..6."""
    if w < 1 or w > 6:
        return 0
    return (v * w) & 0xFFF


def _bc1(b, p, mode):
    """dec_bc1 — 64-bit BC1 block, texel p (0..15) -> (r,g,b,a) bytes.
    mode bit0 = has_alpha (the c0<=c1 "black" texel is transparent),
    mode bit1 = force4 (BC2/BC3 colour always uses the non-transparent
    4-colour encoding).  The 3-vs-4 colour choice is colour0>colour1
    for the plain BC1 formats (Vulkan decodes BC1_RGB and BC1_RGBA
    identically except the black texel's alpha)."""
    c0 = b & 0xFFFF
    c1 = (b >> 16) & 0xFFFF
    r0, g0, b0 = _exp5(c0 >> 11), _exp6((c0 >> 5) & 0x3F), _exp5(c0 & 0x1F)
    r1, g1, b1 = _exp5(c1 >> 11), _exp6((c1 >> 5) & 0x3F), _exp5(c1 & 0x1F)
    sel = (b >> (32 + p * 2)) & 3
    a = 0xFF
    if c0 > c1 or (mode & 2):
        if sel == 0:
            r, g, bl = r0, g0, b0
        elif sel == 1:
            r, g, bl = r1, g1, b1
        elif sel == 2:
            r, g, bl = _div3(2 * r0 + r1), _div3(2 * g0 + g1), \
                _div3(2 * b0 + b1)
        else:
            r, g, bl = _div3(r0 + 2 * r1), _div3(g0 + 2 * g1), \
                _div3(b0 + 2 * b1)
    else:
        if sel == 0:
            r, g, bl = r0, g0, b0
        elif sel == 1:
            r, g, bl = r1, g1, b1
        elif sel == 2:
            r, g, bl = (r0 + r1) >> 1, (g0 + g1) >> 1, (b0 + b1) >> 1
        else:
            r, g, bl = 0, 0, 0
            a = 0 if (mode & 1) else 0xFF
    return r, g, bl, a


def _bc4(b, p, is_snorm):
    """dec_bc4 — 64-bit BC4 alpha block, texel p -> u8 weight."""
    a0 = b & 0xFF
    a1 = (b >> 8) & 0xFF
    # SNORM is biased by +128 so one unsigned interpolator serves both.
    u0 = (a0 ^ 0x80) if is_snorm else a0
    u1 = (a1 ^ 0x80) if is_snorm else a1
    idx = (b >> (16 + p * 3)) & 7
    if idx == 0:
        return a0
    if idx == 1:
        return a1
    w1 = (idx - 1) & 7
    w0_7 = (7 - w1) & 7
    w0_5 = (5 - w1) & 7
    if u0 > u1:
        ures = _div7(_scale_w(u0, w0_7) + _scale_w(u1, w1))
    else:
        if idx == 6:
            return 0x81 if is_snorm else 0x00
        if idx == 7:
            return 0x7F if is_snorm else 0xFF
        ures = _div5(_scale_w(u0, w0_5) + _scale_w(u1, w1))
    return (ures ^ 0x80) if is_snorm else ures


def _bc7_lerp4(e0, e1, wi):
    """bc7_lerp4 — e0 + (((e1-e0)*wi + 8) >> 4) via shift-add."""
    return ((e1 * wi + e0 * (15 - wi) + 8) >> 4) & 0xFF


def _bc7(b, p):
    """dec_bc7 — full 128-bit BC7 block, texel p -> (r,g,b,a) bytes."""
    if (b & 0x7F) == 0x40:                    # b[6:0] == 7'b100_0000
        r0 = (((b >> 7) & 0x7F) << 1) | ((b >> 63) & 1)
        r1 = (((b >> 14) & 0x7F) << 1) | ((b >> 64) & 1)
        g0 = (((b >> 21) & 0x7F) << 1) | ((b >> 63) & 1)
        g1 = (((b >> 28) & 0x7F) << 1) | ((b >> 64) & 1)
        b0 = (((b >> 35) & 0x7F) << 1) | ((b >> 63) & 1)
        b1 = (((b >> 42) & 0x7F) << 1) | ((b >> 64) & 1)
        a0 = (((b >> 49) & 0x7F) << 1) | ((b >> 63) & 1)
        a1 = (((b >> 56) & 0x7F) << 1) | ((b >> 64) & 1)
        # widx = (p==0) ? {1'b0, b[67:65]} : b[64+p*4 +: 4]
        widx = (((b >> 65) & 7) << 1) if p == 0 else \
            (b >> (64 + p * 4)) & 0xF
    else:
        r0, r1 = (b >> 8) & 0xFF, (b >> 16) & 0xFF
        g0, g1 = (b >> 24) & 0xFF, (b >> 32) & 0xFF
        b0, b1 = (b >> 40) & 0xFF, (b >> 48) & 0xFF
        has_a = ((b & 0x1F) == 0x10 or (b & 0x3F) == 0x20 or
                 (b & 0xFF) == 0x80)
        a0 = (b >> 56) & 0xFF if has_a else 0xFF
        a1 = (b >> 64) & 0xFF if has_a else 0xFF
        widx = ((b >> (80 + p * 3)) & 7) << 1
    return (_bc7_lerp4(r0, r1, widx & 0xF),
            _bc7_lerp4(g0, g1, widx & 0xF),
            _bc7_lerp4(b0, b1, widx & 0xF),
            _bc7_lerp4(a0, a1, widx & 0xF))


def _bc6h(b, p, is_signed):
    """dec_bc6h — 128-bit BC6H block, texel p -> (r,g,b,a) fp16 u16s."""
    def ep(hi, lo, sign_bit):
        return (((b >> sign_bit) & 1) << 15 if is_signed else 0) | \
               (((b >> lo) & 0x3FF) << 5)
    r0 = ep(0, 5, 14);  g0 = ep(0, 15, 24); b0 = ep(0, 25, 34)
    r1 = ep(0, 35, 44); g1 = ep(0, 45, 54); b1 = ep(0, 55, 64)
    idx = (b >> (64 + p * 4)) & 0xF
    sel = idx >> 3
    r = r1 if sel else r0
    g = g1 if sel else g0
    bl = b1 if sel else b0
    return r & 0xFFFF, g & 0xFFFF, bl & 0xFFFF, 0x3C00


def decode(fmt, blk, tx_i, ty_i):
    """g6lc_apu_bc_dec — device fmt id + 128-bit block + in-block texel
    (tx_i,ty_i in 0..3) -> (rgba[4], is_fp16).  rgba entries are u16:
    UNORM codecs give {8'h0,byte}; BC6H gives raw fp16 (is_fp16=1)."""
    codec = BC_CODEC[fmt & 0x3F]
    p = ((ty_i & 3) << 2) | (tx_i & 3)         # pidx = {ty_i, tx_i}
    lo = blk & 0xFFFFFFFFFFFFFFFF             # blk_i[63:0]
    hi = (blk >> 64) & 0xFFFFFFFFFFFFFFFF     # blk_i[127:64]
    # signed applies only to the paired snorm/sfloat families
    # (BC4_SNORM=5, BC5_SNORM=7, BC6H_SFLOAT=9) — BC3's alpha is always
    # UNORM even though codec 3 is odd.
    signed = codec in (5, 7, 9)
    if codec == 0:                            # BC1_RGB_UNORM
        r, g, bl, a = _bc1(lo, p, 0)          # mode-select, opaque
        return [r, g, bl, a], False
    if codec == 1:                            # BC1_RGBA_UNORM
        r, g, bl, a = _bc1(lo, p, 1)          # mode-select, alpha
        return [r, g, bl, a], False
    if codec == 2:                            # BC2_UNORM
        r, g, bl, _ = _bc1(hi, p, 2)          # colour forced 4-colour
        a4 = (blk >> (p * 4)) & 0xF
        return [r, g, bl, (a4 << 4) | a4], False
    if codec == 3:                            # BC3_UNORM
        r, g, bl, _ = _bc1(hi, p, 2)          # colour forced 4-colour
        a = _bc4(lo, p, signed)               # alpha always UNORM
        return [r, g, bl, a], False
    if codec in (4, 5):                       # BC4_UNORM / BC4_SNORM
        a = _bc4(lo, p, signed)
        return [a, 0, 0, 0xFF], False
    if codec in (6, 7):                       # BC5_UNORM / BC5_SNORM
        r = _bc4(lo, p, signed)
        g = _bc4(hi, p, signed)
        return [r, g, 0, 0xFF], False
    if codec in (8, 9):                       # BC6H_U/SFLOAT
        return list(_bc6h(blk, p, signed)), True
    # codec 10 (and any default): BC7_UNORM / BC7_SRGB
    r, g, bl, a = _bc7(blk, p)
    return [r, g, bl, a], False
