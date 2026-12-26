#!/usr/bin/env python3
# Focused tex_bc generator test: emit base vectors for tex_bc only,
# run the lavapipe oracle, and report the RAW oracle-vs-model word
# comparison (bypassing oracle_image's Gate-2 fallback) so real BC
# decode disagreements surface instead of being masked.
import os, sys, struct, tempfile, shutil

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import shader_vectors as sv

OUT = tempfile.mkdtemp(prefix='texbc_')
sv.OUT = OUT
CORPUS = os.path.join(HERE, 'corpus')

desc = sv.DESC['tex_bc']
spv = os.path.join(CORPUS, 'tex_bc.spv')
words = sv.read_spv(spv)

# scanner self-check (commit gate)
sc = sv.spirv_scan.Scanner(words)
sc.scan()
sc.emit_tab(os.path.join(OUT, 'tex_bc.tab'))
print('scanner OK')

for seed in (1,):
    inputs = sv.gen_inputs(desc, seed)
    base, mc = sv.emit('tex_bc', seed, words, desc, inputs)
    print('emit base ->', base)
    r = sv.run_oracle(spv, base + '.desc.json', base + '.out.bin')
    print('oracle rc=', r.returncode, r.stderr.strip()[:200])
    if r.returncode != 0:
        continue
    data = open(base + '.out.bin', 'rb').read()
    owords = list(struct.unpack('<%dI' % (len(data) // 4), data))
    # model words for out bindings (mc[1] = model_words flat)
    mwords = mc[1]
    # compare ONLY the output binding (binding 7) region.
    # bindings order: 7 image binds (out=0) then 1 SSBO (out=1).
    # oracle dump concatenates ALL binds in order; out words are the
    # last binding's `w` words.  model mwords is only out-binding words.
    ob = desc['bindings'][-1]
    ow = ob[2]
    oracle_out = owords[-ow:] if len(owords) >= ow else owords
    print('oracle out words=%d model out words=%d' %
          (len(oracle_out), len(mwords)))
    n = min(len(oracle_out), len(mwords))
    mism = 0
    for k in range(n):
        xo, xm = oracle_out[k], mwords[k]
        if xo != xm:
            fa = struct.unpack('<f', struct.pack('<I', xm))[0]
            fb = struct.unpack('<f', struct.pack('<I', xo))[0]
            ulp = sv.ulpd(xm, xo)
            if mism < 20:
                print('  word %3d oracle=%08x model=%08x  f=%.6g/%.6g ulp=%d'
                      % (k, xo, xm, fb, fa, ulp))
            mism += 1
    print('TOTAL mismatched words=%d / %d' % (mism, n))
    # also dump first few oracle/model vec4s for eyeball
    for k in range(0, min(16, n), 4):
        print('  [%2d] oracle %s' % (k, ' '.join('%08x' % oracle_out[k+j] for j in range(4))))
        print('       model  %s' % (' '.join('%08x' % mwords[k+j] for j in range(4))))
print('OUT dir:', OUT)
