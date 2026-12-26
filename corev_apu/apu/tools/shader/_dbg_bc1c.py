#!/usr/bin/env python3
# Get exact oracle u8 for the failing BC2 texel + test lavapipe formula
# hypotheses for BC1 sel2/sel3 interpolation.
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
import subprocess
r = sv.run_oracle(spv, base+'.desc.json', base+'.out.bin')
data = open(base+'.out.bin','rb').read()
ow = list(struct.unpack('<%dI'%(len(data)//4), data))
ob = desc['bindings'][-1]; owords = ow[-ob[2]:]
# bc2n group vec1 = lane1 -> owords index vec*4.. ; vec numbering: group*8+lane?
# bc2n is group0 -> vecs 0..7 = lanes.  vec1 = lane1.
for vec in (0,1,2):
    k = vec*4
    vals=[]
    for c in range(4):
        f = struct.unpack('<f',struct.pack('<I',owords[k+c]))[0]
        vals.append(round(f*255))
    print('oracle bc2n vec%d u8='%vec, vals)

# Now decode block(1,2) p=1 manually under hypotheses
spec = dict(w=32,h=16,fmt=48); buf=b''.join(struct.pack('<I',w) for w in sv.img_init(spec,1))
off=2*128+1*16; blk=int.from_bytes(buf[off:off+16],'little'); hi=(blk>>64)&0xFFFFFFFFFFFFFFFF
c0=hi&0xFFFF; c1=(hi>>16)&0xFFFF
print('c0=%04x c1=%04x'%(c0,c1))
# hypothesis A: expand-then-interp floor  (current div3 -> round?)
# hypothesis B: interp in 565 space then expand
def e5(v): return ((v<<3)|(v>>2))&0xFF
def e6(v): return ((v<<2)|(v>>4))&0xFF
def chan(c,sh,fn,bits):
    return fn((c>>sh)&((1<<bits)-1))
# per-channel 565 fields: r=bits15:11(5), g=bits10:5(6), b=bits4:0(5)
for name,fn,bits,sh in (('R',e5,5,11),('G',e6,6,5),('B',e5,5,0)):
    a0=fn((c0>>sh)&((1<<bits)-1)); a1=fn((c1>>sh)&((1<<bits)-1))
    # sel2 = (2*a0+a1)/3
    fl=(2*a0+a1)//3; rn=(2*a0+a1+1)//3  # floor vs round-half-up
    # interp-in-565 then expand
    i5=(2*((c0>>sh)&((1<<bits)-1))+((c1>>sh)&((1<<bits)-1)))//3
    print('%s ep=(%d,%d) sel2 floor=%d round=%d 565interp->exp=%d'%(name,a0,a1,fl,rn,fn(i5)))
