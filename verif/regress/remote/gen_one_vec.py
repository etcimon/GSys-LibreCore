#!/usr/bin/env python3
"""Generate sh_vectors for a single DESC entry, replicating
shader_vectors.main()'s per-name flow (tab + seeds + oracle/model
.exp + bad arm).  Usage: gen_one_vec.py <name>"""
import os
import struct
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)),
                                '..', '..', '..', 'corev_apu', 'apu',
                                'tools', 'shader'))
import shader_vectors as sv


def main():
    name = sys.argv[1]
    desc = sv.DESC[name]
    spv = os.path.join(sv.CORPUS, name + '.spv')
    words = sv.read_spv(spv)
    fwords = fspv = None
    if desc.get('spec'):
        fwords = sv.specialize(list(words), sv._spec_entries(desc['spec']))
        import tempfile
        fd, fspv = tempfile.mkstemp(suffix='.spv', prefix=name + '_')
        os.close(fd)
        open(fspv, 'wb').write(b''.join(
            struct.pack('<I', w & 0xFFFFFFFF) for w in fwords))
    sc = sv.spirv_scan.Scanner(words)
    try:
        sc.scan()
    except sv.spirv_scan.Fault as f:
        print('%s: COMMIT FAULT %s opcode=%d word=%d' %
              (name, sv.spirv_scan.FAULT_NAME[f.code], f.opcode, f.word))
        return 1
    sc.emit_tab(os.path.join(sv.OUT, name + '.tab'))
    oracle_ok = sv.build_oracle()
    for seed in sv.SEEDS:
        inputs = sv.gen_inputs(desc, seed)
        base, mc = sv.emit(name, seed, words, desc, inputs,
                           model_words=fwords)
        if oracle_ok:
            out_bin = base + '.out.bin'
            r = sv.run_oracle(fspv or spv, base + '.desc.json', out_bin)
            if r.returncode != 0:
                print('%s_%d: oracle failed: %s — ORACLE section carries '
                      'model words' % (name, seed, r.stderr.strip()))
                sv.emit(name, seed, words, desc, inputs,
                        oracle_out=sv.oracle_image(mc[1], mc, desc),
                        model_cache=mc)
                continue
            data = open(out_bin, 'rb').read()
            owords = list(struct.unpack('<%dI' % (len(data) // 4), data))
            o2 = sv.oracle_image(owords, mc, desc)
            if o2 != owords:
                print('%s_%d: oracle beyond Gate-2 tolerance — ORACLE '
                      'section carries model words' % (name, seed))
            sv.emit(name, seed, words, desc, inputs,
                    oracle_out=o2, model_cache=mc)
    if desc.get('cf'):
        bwords, fcode, fopc = sv.inject_bad_cf(words)
    else:
        bwords, _ = sv.inject_bad(words)
        fcode, fopc = sv.spirv_scan.FAULT['OPCODE'], 13
    inputs = sv.gen_inputs(desc, 7)
    base, _mc = sv.emit(name + '_bad', 0, bwords, desc, inputs,
                        expect_fault=(fcode, fopc))
    print('%s: vectors written (%s)' % (name, base))
    # ---- 4b-opt pass (mirror of main()): emit <name>_opt_{1..3} when
    # corpus/<name>_opt.spv exists ------------------------------------
    ospv = os.path.join(sv.CORPUS, name + '_opt.spv')
    if not os.path.exists(ospv):
        return 0
    owords_in = sv.read_spv(ospv)
    sc = sv.spirv_scan.Scanner(owords_in)
    try:
        sc.scan()
    except sv.spirv_scan.Fault as f:
        print('%s_opt: COMMIT FAULT %s opcode=%d word=%d' %
              (name, sv.spirv_scan.FAULT_NAME[f.code], f.opcode, f.word))
        return 1
    sc.emit_tab(os.path.join(sv.OUT, name + '_opt.tab'))
    for seed in sv.SEEDS:
        inputs = sv.gen_inputs(desc, seed)
        base, mc = sv.emit(name + '_opt', seed, owords_in, desc, inputs)
        if oracle_ok:
            out_bin = base + '.out.bin'
            r = sv.run_oracle(ospv, base + '.desc.json', out_bin)
            if r.returncode != 0:
                print('%s_opt_%d: oracle failed: %s — ORACLE section '
                      'carries model words' % (name, seed, r.stderr.strip()))
                sv.emit(name + '_opt', seed, owords_in, desc, inputs,
                        oracle_out=sv.oracle_image(mc[1], mc, desc),
                        model_cache=mc)
                continue
            data = open(out_bin, 'rb').read()
            owords = list(struct.unpack('<%dI' % (len(data) // 4), data))
            o2 = sv.oracle_image(owords, mc, desc)
            if o2 != owords:
                print('%s_opt_%d: oracle beyond Gate-2 tolerance — '
                      'ORACLE section carries model words' % (name, seed))
            sv.emit(name + '_opt', seed, owords_in, desc, inputs,
                    oracle_out=o2, model_cache=mc)
    print('%s_opt: vectors written' % name)
    return 0


if __name__ == '__main__':
    sys.exit(main())
