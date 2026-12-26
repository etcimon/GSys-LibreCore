#!/usr/bin/env python3
# Channel-level oracle-vs-model diff for tex_bc267 (BC2/BC4S/BC5S/
# BC6H_U/BC6H_S/BC7).  Prints per-vec4 fp32 oracle vs model words and
# flags mismatches.
import os, sys, struct, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
OUT = tempfile.mkdtemp(prefix='texbc267_'); sv.OUT = OUT
desc = sv.DESC['tex_bc267']
spv = os.path.join(HERE, 'corpus', 'tex_bc267.spv')
words = sv.read_spv(spv)
sc = sv.spirv_scan.Scanner(words); sc.scan()
NAMES = ['bc2n', 'bc2l', 'bc4s', 'bc5s', 'bc6un', 'bc6sl', 'bc7l', 'fetch']
for seed in (1, 2, 3):
    inputs = sv.gen_inputs(desc, seed)
    base, mc = sv.emit('tex_bc267', seed, words, desc, inputs)
    r = sv.run_oracle(spv, base + '.desc.json', base + '.out.bin')
    if r.returncode != 0:
        print('seed', seed, 'oracle FAIL', r.stderr.strip()); continue
    data = open(base + '.out.bin', 'rb').read()
    ow = list(struct.unpack('<%dI' % (len(data)//4), data))
    ob = desc['bindings'][-1]; owords = ow[-ob[2]:]
    mw = mc[1]
    nbad = 0
    for vec in range(64):
        w0 = vec * 4
        grp = vec // 8; lane = vec % 8
        diffs = []
        for c in range(4):
            k = w0 + c
            fa = struct.unpack('<f', struct.pack('<I', mw[k]))[0]
            fb = struct.unpack('<f', struct.pack('<I', owords[k]))[0]
            if fb != fa:
                diffs.append('%s:%.5g/%.5g' % ('RGBA'[c], fb, fa))
        if diffs:
            nbad += 1
            print('seed%d vec%2d %-6s lane%d  %s' % (seed, vec, NAMES[grp], lane, ' '.join(diffs)))
    print('seed', seed, 'mismatched vec4:', nbad, '/64')
