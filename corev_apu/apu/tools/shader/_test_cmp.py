#!/usr/bin/env python3
# Compare RAW oracle vs model output for an existing uncompressed
# UNORM texture vector to see if ulp=1 gaps are pre-existing/expected.
import os, sys, struct, tempfile
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv
OUT = tempfile.mkdtemp(prefix='cmp_'); sv.OUT = OUT
CORPUS = os.path.join(HERE, 'corpus')
for nm in ('texfetch_r8unorm', 'texfetch', 'texlod_lin'):
    desc = sv.DESC[nm]
    spv = os.path.join(CORPUS, nm + '.spv')
    words = sv.read_spv(spv)
    inputs = sv.gen_inputs(desc, 1)
    base, mc = sv.emit(nm, 1, words, desc, inputs)
    r = sv.run_oracle(spv, base + '.desc.json', base + '.out.bin')
    if r.returncode != 0:
        print(nm, 'oracle rc', r.returncode); continue
    data = open(base + '.out.bin', 'rb').read()
    owords = list(struct.unpack('<%dI' % (len(data)//4), data))
    ob = desc['bindings'][-1]; ow = ob[2]
    oracle_out = owords[-ow:]
    mwords = mc[1]
    mism1 = sum(1 for k in range(min(len(oracle_out), len(mwords)))
                if oracle_out[k] != mwords[k] and sv.ulpd(oracle_out[k], mwords[k]) <= 1)
    mismB = sum(1 for k in range(min(len(oracle_out), len(mwords)))
                if oracle_out[k] != mwords[k] and sv.ulpd(oracle_out[k], mwords[k]) > 2)
    print('%s: out=%d words, ulp<=1 mism=%d, ulp>2 mism=%d' %
          (nm, len(mwords), mism1, mismB))
