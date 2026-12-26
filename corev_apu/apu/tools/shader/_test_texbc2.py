#!/usr/bin/env python3
# Per-region oracle-vs-model diff for tex_bc: NEAREST/fetch regions
# (pure BC decode) vs LINEAR regions (filtering).  Reports max abs
# diff per region to see if decode is within the 'u' 0.005 class.
import os, sys, struct, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
OUT = tempfile.mkdtemp(prefix='texbc_'); sv.OUT = OUT
desc = sv.DESC['tex_bc']
spv = os.path.join(HERE, 'corpus', 'tex_bc.spv')
words = sv.read_spv(spv)
sc = sv.spirv_scan.Scanner(words); sc.scan()
for seed in (1, 2, 3):
    inputs = sv.gen_inputs(desc, seed)
    base, mc = sv.emit('tex_bc', seed, words, desc, inputs)
    r = sv.run_oracle(spv, base + '.desc.json', base + '.out.bin')
    if r.returncode != 0:
        print('seed', seed, 'oracle rc', r.returncode); continue
    data = open(base + '.out.bin', 'rb').read()
    ow = list(struct.unpack('<%dI' % (len(data)//4), data))
    ob = desc['bindings'][-1]; owords = ow[-ob[2]:]
    mw = mc[1]
    # regions: name -> (word_lo, word_hi)
    regs = [('BC1_NEAR',0,32),('BC1_LIN',32,64),('BC3_NEAR',64,96),
            ('BC3_LIN',96,128),('BC4_LIN',128,160),('BC5_LIN',160,192),
            ('BC1_SRGB',192,224),('BC1_FETCH',224,256)]
    print('=== seed', seed, '===')
    for nm, lo, hi in regs:
        mx = 0.0; nbad = 0; nw = 0
        for k in range(lo, hi):
            if k >= len(mw): break
            fa = struct.unpack('<f', struct.pack('<I', mw[k]))[0]
            fb = struct.unpack('<f', struct.pack('<I', owords[k]))[0]
            d = abs(fa - fb); nw += 1
            if d > mx: mx = d
            if d > 0.005: nbad += 1
        print('  %-9s maxdiff=%.5f  >0.005:%d/%d' % (nm, mx, nbad, nw))
