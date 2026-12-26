#!/usr/bin/env python3
# ULP-aware oracle-vs-model diff for tex_bc267.  Replicates tb ulpd():
# same-sign float ULP = |bits_a - bits_b|; sign-diff = huge.  Reports
# per-format-group max ULP and count of channels >2 ULP (the TB gate).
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

def ulpd(a, b):
    if a == b: return 0
    if (a & 0x7FFFFFFF) == 0 and (b & 0x7FFFFFFF) == 0: return 0
    if (a >> 23) & 0xFF == 0xFF and (a & 0x7FFFFF) != 0 and \
       (b >> 23) & 0xFF == 0xFF and (b & 0x7FFFFF) != 0: return 0
    if (a >> 31) != (b >> 31): return 0x7FFFFFFF
    return abs(a - b)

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
    gmax = [0]*8; gfail = [0]*8; gtot = [0]*8
    for vec in range(64):
        w0 = vec * 4
        grp = vec // 8
        for c in range(4):
            k = w0 + c
            xo = owords[k]; xm = mw[k]
            gtot[grp] += 1
            u = ulpd(xo, xm)
            if u > gmax[grp]: gmax[grp] = u
            if u > 2:
                gfail[grp] += 1
                if gfail[grp] <= 3:
                    fa = struct.unpack('<f', struct.pack('<I', xm))[0]
                    fb = struct.unpack('<f', struct.pack('<I', xo))[0]
                    print('  seed%d %s vec%d ch%d oracle=%.6g model=%.6g ulp=%d'
                          % (seed, NAMES[grp], vec, c, fb, fa, u))
    print('seed', seed)
    for g in range(8):
        print('   %-6s maxulp=%-10d >2ulp=%-4d /%d'
              % (NAMES[g], gmax[g], gfail[g], gtot[g]))
