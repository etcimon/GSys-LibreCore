#!/usr/bin/env python3
import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import bc_dec

# codec index -> device fmt (UNORM variant)
FMT = [44, 46, 48, 50, 52, 53, 54, 55, 56, 57, 58]

def mkblk(words):
    b = 0
    for i, w in enumerate(words):      # words[0] = bits[127:96]
        b |= (w & 0xFFFFFFFF) << (32 * (3 - i))
    return b

BLK = [
    [0x00000000, 0x00000000, 0x9E370000, 0x001FF800],  # 0 BC1_RGB
    [0x00000000, 0x00000000, 0x3C6E0000, 0x001FF800],  # 1 BC1_RGBA
    [0x00000000, 0x001FF800, 0xDAA66D2C, 0x7DDF743F],  # 2 BC2
    [0x00000000, 0x001FF800, 0x78DDE6E5, 0xFD29F054],  # 3 BC3
    [0x00000000, 0x00000003, 0x1715609F, 0x7C7400E0],  # 4 BC4_UNORM
    [0x00000000, 0x00000003, 0xB54CDA58, 0xFBBE00E0],  # 5 BC4_SNORM
    [0x00000000, 0x000000C0, 0x53845412, 0x7B0900E0],  # 6 BC5_UNORM
    [0x00000000, 0x000000C0, 0xF1BBCDCB, 0xFA5300E0],  # 7 BC5_SNORM
    [0x00000000, 0x00000005, 0x8FF34785, 0x799E5CBD],  # 8 BC6H_U
    [0x00000000, 0x00000006, 0x2E2AC13E, 0xF8E8D8D2],  # 9 BC6H_S
    [0x00000000, 0x00000006, 0xCC623AF8, 0x783354E7],  # 10 BC7
]

for codec in range(11):
    blk = mkblk(BLK[codec])
    rgba, isf = bc_dec.decode(FMT[codec], blk, 1, 2)   # tx=1, ty=2 -> p=9
    # EXP packs {A,B,G,R} each as 16-bit; UNORM ch = u8 (0x00XX), fp16 raw.
    a, b, g, r = rgba[3], rgba[2], rgba[1], rgba[0]
    exp = (a << 48) | (b << 32) | (g << 16) | r
    print('    64\'h%016X, // %d  r=%04X g=%04X b=%04X a=%04X%s' %
          (exp, codec, r & 0xFFFF, g & 0xFFFF, b & 0xFFFF, a & 0xFFFF,
           ' fp16' if isf else ''))
