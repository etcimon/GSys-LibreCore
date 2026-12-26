#!/usr/bin/env python3
# Channel-level oracle-vs-model diff for tex_bc NEAREST/fetch regions.
import os, sys, struct, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
OUT = tempfile.mkdtemp(prefix='texbc_'); sv.OUT = OUT
desc = sv.DESC['tex_bc']
spv = os.path.join(HERE, 'corpus', 'tex_bc.spv')
words = sv.read_spv(spv)
sc = sv.spirv_scan.Scanner(words); sc.scan()
seed = 1
inputs = sv.gen_inputs(desc, seed)
base, mc = sv.emit('tex_bc', seed, words, desc, inputs)
r = sv.run_oracle(spv, base + '.desc.json', base + '.out.bin')
data = open(base + '.out.bin', 'rb').read()
ow = list(struct.unpack('<%dI' % (len(data)//4), data))
ob = desc['bindings'][-1]; owords = ow[-ob[2]:]
mw = mc[1]
# vec4 index -> which output: words/4. print RGBA diffs for BC3_NEAR(16-23),BC1_SRGB(48-55),BC1_FETCH(56-63)
for vec in list(range(16,24))+list(range(48,64)):
    w0 = vec*4
    row = []
    for c in range(4):
        k = w0+c
        fa = struct.unpack('<f', struct.pack('<I', mw[k]))[0]
        fb = struct.unpack('<f', struct.pack('<I', owords[k]))[0]
        row.append('%.4f/%.4f' % (fb, fa))
    print('vec%2d  R %s  G %s  B %s  A %s' % (vec, *row))
