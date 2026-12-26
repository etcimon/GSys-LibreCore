#!/usr/bin/env python3
# Exact fp32 bits of oracle bc2n interpolated texels -> nail the formula.
import os, sys, struct, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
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
for vec in (0,1,2):
    print('vec%d oracle fp32 hex/val:'%vec)
    for c in range(4):
        w = owords[vec*4+c]
        f = struct.unpack('<f',struct.pack('<I',w))[0]
        # also model
        mw = mc[1][vec*4+c]
        fm = struct.unpack('<f',struct.pack('<I',mw))[0]
        print('  ch%d orc=%08x %.7f   model=%08x %.7f'%(c,w,f,mw,fm))
