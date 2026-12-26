#!/usr/bin/env python3
# Decode the blocks hit by bc2n lanes 0,1,2 and compare endpoint texels
# (sel0/sel1) to oracle u8 -> reverse-engineer lavapipe 565->888 expand.
import os, sys, struct, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
import bc_dec
OUT = tempfile.mkdtemp(prefix='t_'); sv.OUT = OUT
desc = sv.DESC['tex_bc267']
spv = os.path.join(HERE,'corpus','tex_bc267.spv')
words = sv.read_spv(spv); sc = sv.spirv_scan.Scanner(words); sc.scan()
inputs = sv.gen_inputs(desc, 1)
base, mc = sv.emit('tex_bc267', 1, words, desc, inputs)
r = sv.run_oracle(spv, base+'.desc.json', base+'.out.bin')
data = open(base+'.out.bin','rb').read()
ow = list(struct.unpack('<%dI'%(len(data)//4), data))
ob = desc['bindings'][-1]; owords = ow[-ob[2]:]
def ou8(vec):
    return [round(struct.unpack('<f',struct.pack('<I',owords[vec*4+c]))[0]*255) for c in range(4)]
# lane -> uv -> texel (NEAREST floor(uv*dim))
for i in range(8):
    u = 0.06 + i*0.115
    v = 0.05 + ((i*3+1)&7)*0.115
    tx = int(u*32); ty = int(v*16)
    bx, by = tx>>2, ty>>2; px, py = tx&3, ty&3
    p = (py<<2)|px
    spec = dict(w=32,h=16,fmt=48)
    buf = b''.join(struct.pack('<I',w) for w in sv.img_init(spec,1))
    off = by*128 + bx*16
    blk = int.from_bytes(buf[off:off+16],'little'); hi=(blk>>64)&0xFFFFFFFFFFFFFFFF
    c0=hi&0xFFFF; c1=(hi>>16)&0xFFFF
    sel=(hi>>(32+p*2))&3
    rgba,_ = bc_dec.decode(48, blk, px, py)
    print('lane%d texel(%2d,%2d) blk(%d,%d) p=%2d sel%d c0=%04x c1=%04x'%(i,tx,ty,bx,by,p,sel,c0,c1))
    print('   model=%s  oracle=%s'%(rgba, ou8(i)))
