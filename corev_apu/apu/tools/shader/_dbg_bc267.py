#!/usr/bin/env python3
# Dump the BC2/BC7 image block bytes + per-texel bc_dec.decode for the
# texels that mismatch, to isolate decode-vs-filter.
import os, sys, struct, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
import bc_dec
OUT = tempfile.mkdtemp(prefix='texbc267_'); sv.OUT = OUT
desc = sv.DESC['tex_bc267']
spv = os.path.join(HERE, 'corpus', 'tex_bc267.spv')
words = sv.read_spv(spv)
sc = sv.spirv_scan.Scanner(words); sc.scan()
seed = 1
inputs = sv.gen_inputs(desc, seed)
base, mc = sv.emit('tex_bc267', seed, words, desc, inputs)
r = sv.run_oracle(spv, base + '.desc.json', base + '.out.bin')
data = open(base + '.out.bin', 'rb').read()
ow = list(struct.unpack('<%dI' % (len(data)//4), data))
ob = desc['bindings'][-1]; owords = ow[-ob[2]:]
mw = mc[1]
# bc2n is binding0 fmt48 NEAREST.  vec group 0 = bc2n (8 invocations).
# print oracle vs model for bc2n group and locate worst texel
for vec in range(8):
    w0 = vec*4
    line=[]
    for c in range(4):
        k=w0+c
        xo=struct.unpack('<f',struct.pack('<I',owords[k]))[0]
        xm=struct.unpack('<f',struct.pack('<I',mw[k]))[0]
        line.append('o=%.4f m=%.4f'%(xo,xm))
    print('bc2n vec%d'%vec, ' | '.join(line))
