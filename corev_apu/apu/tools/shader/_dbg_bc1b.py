#!/usr/bin/env python3
# Regenerate BC2 image bytes, pull block (1,2), decode texel (1,0)->p=1
# and dump the BC1 endpoints/indices + both rounding variants.
import os, sys, struct
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
import bc_dec

spec = dict(w=32, h=16, fmt=48)   # BC2_UNORM
words = sv.img_init(spec, 1)       # seed=1
buf = b''.join(struct.pack('<I', w) for w in words)
bpp = 16; aw = 8; ah = 4; pit = (aw*bpp+63)&~63
# texel (5,8) -> block bx=1,by=2 ; in-block (1,0) -> p = (0<<2)|1 = 1
bx, by = 1, 2
off = by*pit + bx*bpp
blk = int.from_bytes(buf[off:off+16], 'little')
print('block bytes:', buf[off:off+16].hex())
hi = (blk>>64)&0xFFFFFFFFFFFFFFFF
print('BC1 color hi=%016x  alpha-lo=%016x'%(hi, blk&0xFFFFFFFFFFFFFFFF))
# decode all 16 texels, show r,g,b,a and the sel used
c0 = hi & 0xFFFF; c1 = (hi>>16)&0xFFFF
r0,g0,b0 = bc_dec._exp5(c0>>11), bc_dec._exp6((c0>>5)&0x3F), bc_dec._exp5(c0&0x1F)
r1,g1,b1 = bc_dec._exp5(c1>>11), bc_dec._exp6((c1>>5)&0x3F), bc_dec._exp5(c1&0x1F)
print('c0=%04x c1=%04x  c0>c1=%s'%(c0,c1,c0>c1))
print('ep0 rgb565->888: %d %d %d'%(r0,g0,b0))
print('ep1 rgb565->888: %d %d %d'%(r1,g1,b1))
for p in range(16):
    sel=(hi>>(32+p*2))&3
    rgba,isf = bc_dec.decode(48, blk, p&3, (p>>2)&3)
    print('p%2d sel%d -> r=%3d g=%3d b=%3d a=%3d  (u8/255: %.4f %.4f %.4f)'%(
        p,sel,rgba[0],rgba[1],rgba[2],rgba[3],
        rgba[0]/255.0,rgba[1]/255.0,rgba[2]/255.0))
