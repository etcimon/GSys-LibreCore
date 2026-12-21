#!/usr/bin/env python3
# Copyright 2026 Etienne Cimon
# SPDX-License-Identifier: MIT
#
# gen_mathelper_golden.py — emit the golden D[8][8] result planes for
# tb_g6lc_apu_mathelper as a SystemVerilog include (mathelper_golden.svh).
#
# The bench previously computed golden at runtime through a second clocked
# fpnew_fma instance; that nested timing-task structure made Verilator's
# --timing (V3Timing) pass explode at elaboration.  Golden is therefore
# precomputed here and streamed to the bench as constants.
#
# Bit-exactness:
#   * FP modes use spirv_model.ffma — the proven exact-Fraction fp32 FMADD
#     model that the shwave RTL-vs-model checks already verify against
#     lavapipe.  Test operands are all finite (no NaN/Inf), so correctly-
#     rounded fp32 FMA is unambiguous.
#   * fp16<->fp32 widening/narrowing replicate g6lc_apu_mathelper's own
#     f16_f32 (ae base 112) / f32_f16 (RNE) exactly — matching
#     spirv_model.f16_f32/f32_f16 now that both carry the exact IEEE-754
#     ae=112 subnormal exponent base (the prior ae=113 was off by 2x).
#   * Integer modes replicate the DUT's per-step 64-bit product +
#     signed/unsigned accumulate with per-k saturating or wrapping clamp.
#
# The fill patterns below MUST stay in lockstep with the fill_* tasks in
# tb_g6lc_apu_mathelper.sv and the run order in its initial block:
#   run 0: mode0 FP32        fill_fp32     sat=0
#   run 1: mode1 FP16xFP16+FP32 fill_fp16x32 sat=0
#   run 2: mode2 FP16xFP16+FP16 fill_fp16   sat=0
#   run 3: mode3 INT8xINT8   fill_i8       sat=1
#   run 4: mode4 UINT8xUINT8 fill_u8       sat=1
#   run 5: mode5 INT8xUINT8  fill_mixed    sat=1
#   run 6: mode3 INT8xINT8   fill_i8       sat=0 (wrap)
#   run 7: mode4 UINT8xUINT8 fill_u8       sat=0 (wrap)
#   run 8: mode5 INT8xUINT8  fill_mixed    sat=0 (wrap)

import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.abspath(os.path.join(_HERE, "..", "..", ".."))
sys.path.insert(0, os.path.join(_ROOT, "corev_apu", "apu", "tools", "shader"))
import spirv_model as sm  # noqa: E402  (ffma only; local f16_f32/f32_f16 mirror it)

MM = NN = KK = 8

# ---------------------------------------------------------------- pools --
FPV = [
    0x3F800000, 0xBF800000, 0x40000000, 0xC0000000,  # +-1.0 +-2.0
    0x3FC00000, 0xBFC00000, 0x3DCCCCCD, 0xBDCCCCCD,  # +-1.5 +-0.1
    0x00000000, 0x80000000, 0x4B000000, 0xCB000000,  # 0,-0,8.4M,-8.4M
    0x3B000000, 0xBB000000, 0x447A0000, 0xC47A0000,  # small / -1000
]
F16V = [
    0x3C00, 0xBC00, 0x4000, 0xC000,  # +-1 +-2
    0x3800, 0xB800, 0x0201, 0x8201,  # +-0.5, sub 0x0201/0x8201
    0x0001, 0x0000, 0x7BFF, 0xFBFF,  # min-sub, 0, max, -max
    0x3E00, 0xBE00, 0x0400, 0x4400,  # 1.5,-1.5, min-norm,3.0
]
I8V = [
    0x00, 0x01, 0xFF, 0x7F, 0x80, 0x40, 0xC0, 0x10,
    0xF0, 0x7E, 0x81, 0x55, 0xAA, 0x02, 0xFE, 0x3F,
]
U8V = [
    0x00, 0x01, 0xFF, 0x80, 0x7F, 0x40, 0xC0, 0x10,
    0xF0, 0xFE, 0x81, 0x55, 0xAA, 0x02, 0xFD, 0x3F,
]
ICE = [
    0x7FFFFFF0, 0x80000010, 0x00000064, 0xFFFFFF9C,
    0x7FFFFFFF, 0x80000000, 0x00000000, 0xFFFFFFF0,
]

# ------------------------------------------------------- fp16 <-> fp32 ---
def f16_f32(h):
    """Exact fp16->fp32 widening; mirrors DUT/TB f16_f32 (ae base 112)."""
    h &= 0xFFFF
    s = (h >> 15) & 1
    e = (h >> 10) & 0x1F
    m = h & 0x3FF
    if e == 0x1F:
        return (s << 31) | (0xFF << 23) | (m << 13)
    if e == 0:
        if m == 0:
            return s << 31
        i = 9
        while i >= 0 and not (m >> i) & 1:
            i -= 1
        sh = 9 - i
        ae = (112 - sh) & 0xFF
        mant = (m << (sh + 1)) & 0x3FF
        return (s << 31) | (ae << 23) | (mant << 13)
    return (s << 31) | (((e + 112) & 0xFF) << 23) | (m << 13)


def f32_f16(f):
    """fp32->fp16 RNE; mirrors DUT/TB f32_f16 exactly."""
    f &= 0xFFFFFFFF
    fe = (f >> 23) & 0xFF
    s = (f >> 16) & 0x8000
    mn = (1 << 23) | (f & 0x7FFFFF)
    if fe == 0xFF:
        return s | 0x7C00 | (0x200 if (f & 0x7FFFFF) != 0 else 0)
    if fe == 0x00:
        return s
    if fe >= 143:
        return s | 0x7C00
    if fe >= 113:
        rn = s | (((fe - 112) & 0x1F) << 10) | ((f >> 13) & 0x3FF)
        up = ((f >> 12) & 1) and (((f & 0xFFF) != 0) or ((f >> 13) & 1))
        return (rn + 1) & 0xFFFF if up else rn
    sh = (126 - fe) & 0x3F
    if sh > 30:
        return s
    fmn = mn
    r = fmn >> sh
    rem = fmn & ((1 << sh) - 1)
    up = rem > (1 << (sh - 1)) or (rem == (1 << (sh - 1)) and (r & 1))
    if up:
        r += 1
    return s | (r & 0x7FFF)


# ------------------------------------------------------------- int ops ---
def sx8(v):
    v &= 0xFF
    return v - 256 if v >= 128 else v


def zx8(v):
    return v & 0xFF


def s32(x):
    x &= 0xFFFFFFFF
    return x - 0x100000000 if x >= 0x80000000 else x


# ---------------------------------------------------------------- fills ---
def _mat(fill):
    A = [[0] * KK for _ in range(MM)]
    B = [[0] * NN for _ in range(KK)]
    C = [[0] * NN for _ in range(MM)]
    fill(A, B, C)
    return A, B, C


def fill_fp32(A, B, C):
    for m in range(MM):
        for k in range(KK):
            A[m][k] = FPV[(m * 5 + k * 3) % 16]
    for k in range(KK):
        for n in range(NN):
            B[k][n] = FPV[(k * 7 + n * 5 + 3) % 16]
    for m in range(MM):
        for n in range(NN):
            C[m][n] = 0 if (m * 11 + n * 13) % 5 == 0 else FPV[(m * 3 + n * 7 + 1) % 16]


def _fp16_ab(A, B):
    for m in range(MM):
        for k in range(KK):
            A[m][k] = F16V[(m * 5 + k * 3 + 2) % 16]
    A[0][0] = 0x0201
    A[1][1] = 0x8201
    A[2][2] = 0x0001
    for k in range(KK):
        for n in range(NN):
            B[k][n] = F16V[(k * 7 + n * 5 + 5) % 16]
    B[0][0] = 0x3C00
    B[1][1] = 0xBC00


def fill_fp16x32(A, B, C):
    _fp16_ab(A, B)
    for m in range(MM):
        for n in range(NN):
            C[m][n] = 0 if (m * 11 + n * 13) % 5 == 0 else FPV[(m * 3 + n * 7 + 1) % 16]


def fill_fp16(A, B, C):
    _fp16_ab(A, B)
    for m in range(MM):
        for n in range(NN):
            C[m][n] = F16V[(m * 3 + n * 7 + 9) % 16]
    C[0][0] = 0x0201
    C[3][3] = 0x8201


def fill_i8(A, B, C):
    for m in range(MM):
        for k in range(KK):
            A[m][k] = (0xA5A5A5 << 8) | I8V[(m * 5 + k * 3) % 16]
    for k in range(KK):
        for n in range(NN):
            B[k][n] = (0x5A5A5A << 8) | I8V[(k * 7 + n * 5 + 4) % 16]
    for m in range(MM):
        for n in range(NN):
            C[m][n] = ICE[(m * 3 + n) % 8]
    C[0][0] = 0
    C[7][7] = 0
    A[0][0] = (0xA5A5A5 << 8) | 0x7F
    B[0][0] = (0x5A5A5A << 8) | 0x7F


def fill_u8(A, B, C):
    for m in range(MM):
        for k in range(KK):
            A[m][k] = (0x3C3C3C << 8) | U8V[(m * 5 + k * 3 + 1) % 16]
    for k in range(KK):
        for n in range(NN):
            B[k][n] = (0xC3C3C3 << 8) | U8V[(k * 7 + n * 5 + 6) % 16]
    for m in range(MM):
        for n in range(NN):
            C[m][n] = 0xFFFFFFFF if (m + n) % 3 == 0 else U8V[(m * 3 + n * 5) % 16]
    C[1][1] = 0xFFFFFFF0
    C[2][2] = 0x00000010


def fill_mixed(A, B, C):
    for m in range(MM):
        for k in range(KK):
            A[m][k] = (0x999999 << 8) | I8V[(m * 5 + k * 3 + 7) % 16]
    for k in range(KK):
        for n in range(NN):
            B[k][n] = (0x666666 << 8) | U8V[(k * 7 + n * 5 + 2) % 16]
    for m in range(MM):
        for n in range(NN):
            C[m][n] = 0x7FFFFFF8 if (m * 5 + n * 3) % 4 == 0 else \
                ((0xDEAD00 << 8) | I8V[(m + n) % 16])
    A[4][4] = (0x999999 << 8) | 0x80
    B[4][4] = (0x666666 << 8) | 0xFF
    C[4][4] = 0x80000000


FILLS = [fill_fp32, fill_fp16x32, fill_fp16, fill_i8, fill_u8,
         fill_mixed, fill_i8, fill_u8, fill_mixed]
RUN_MODE = [0, 1, 2, 3, 4, 5, 3, 4, 5]
RUN_SAT = [0, 0, 0, 1, 1, 1, 0, 0, 0]
RUN_TAG = ["fp32", "fp16x32", "fp16", "i8sat", "u8sat", "mixsat",
           "i8wrap", "u8wrap", "mixwrap"]


# --------------------------------------------------------------- golden --
def golden_fp(mode, A, B, C):
    D = [[0] * NN for _ in range(MM)]
    for m in range(MM):
        for n in range(NN):
            if mode == 2:
                acc = f16_f32(C[m][n] & 0xFFFF)
            else:
                acc = C[m][n] & 0xFFFFFFFF
            for k in range(KK):
                if mode == 0:
                    a = A[m][k] & 0xFFFFFFFF
                    b = B[k][n] & 0xFFFFFFFF
                else:
                    a = f16_f32(A[m][k] & 0xFFFF)
                    b = f16_f32(B[k][n] & 0xFFFF)
                acc = sm.ffma(a, b, acc)
            D[m][n] = f32_f16(acc) if mode == 2 else acc & 0xFFFFFFFF
    return D


def golden_int(mode, sat, A, B, C):
    D = [[0] * NN for _ in range(MM)]
    for m in range(MM):
        for n in range(NN):
            if mode == 4:
                acc = C[m][n] & 0xFFFFFFFF          # unsigned accumulator
            else:
                acc = s32(C[m][n])                 # signed accumulator
            for k in range(KK):
                a8 = A[m][k] & 0xFF
                b8 = B[k][n] & 0xFF
                if mode == 3:
                    prod = sx8(a8) * sx8(b8)
                elif mode == 4:
                    prod = zx8(a8) * zx8(b8)
                else:
                    prod = sx8(a8) * zx8(b8)
                if mode == 4:
                    total = acc + prod              # both non-negative
                    acc = min(total, 0xFFFFFFFF) if sat else (total & 0xFFFFFFFF)
                else:
                    total = acc + prod
                    if sat:
                        acc = max(-0x80000000, min(0x7FFFFFFF, total))
                    else:
                        acc = s32(total)
            D[m][n] = acc & 0xFFFFFFFF
    return D


def golden(mode, sat, A, B, C):
    if mode < 3:
        return golden_fp(mode, A, B, C)
    return golden_int(mode, sat, A, B, C)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else \
        os.path.join(_HERE, "mathelper_golden.svh")
    lines = []
    lines.append("// AUTO-GENERATED by gen_mathelper_golden.py — do not edit.")
    lines.append("// Golden D[8][8] planes for tb_g6lc_apu_mathelper, one run of")
    lines.append("// 64 (m,n) results per entry, run-major: DEXP_G[run*64 + m*8 + n].")
    lines.append("// Regenerate: python3 verif/tb/apu/gen_mathelper_golden.py <out.svh>")
    flat = []
    for r, (fill, mode, sat, tag) in enumerate(zip(FILLS, RUN_MODE, RUN_SAT, RUN_TAG)):
        A, B, C = _mat(fill)
        D = golden(mode, sat, A, B, C)
        vals = [D[m][n] for m in range(MM) for n in range(NN)]
        assert len(vals) == 64
        flat.extend(vals)
        # spot-print first element for eyeball check
        print("run %d %-8s mode=%d sat=%d  D[0][0]=%08x D[7][7]=%08x" %
              (r, tag, mode, sat, vals[0], vals[63]))
    assert len(flat) == 9 * 64
    lines.append("localparam int unsigned DEXP_G_NRUNS = 9;")
    lines.append("localparam logic [31:0] DEXP_G [0:%d] = '{" % (len(flat) - 1))
    for i in range(0, len(flat), 4):
        chunk = flat[i:i + 4]
        sep = ", " if i + 4 < len(flat) else ""
        lines.append("  " + ", ".join("32'h%08X" % v for v in chunk) + sep)
    lines.append("};")
    text = "\n".join(lines) + "\n"
    with open(out, "w", newline="\n") as fh:
        fh.write(text)
    print("wrote %s (%d bytes, %d golden words)" % (out, len(text), len(flat)))


if __name__ == "__main__":
    main()
