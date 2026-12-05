#!/usr/bin/env python3
import re, sys, time
from collections import Counter
from pathlib import Path

sys.path.insert(0, '/tmp/clkskip-work/sentinel_tools/verif/regress/remote')
from g6lc_tuning_policy import select_policy, class_rules
from g6lc_hyp8_tuning import _scan_tu_markers, _parse_vlt_stats
from g6lc_pack_generated_rows import lower, lower_mux_rows
from g6lc_pack_columns import lower_columns
from g6lc_pack_bit_columns import lower_bit_columns
from g6lc_pack_age_compare import lower_age_compare
from g6lc_pack_scatter_mask import lower_scatter_mask
from g6lc_pack_wide_mux import lower_wide_mux

M = Path('/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model')
plugin = Path('/tmp/clkskip-work/sentinel_tools/verif/regress/remote/hyp8/policies/hyp8_mc_sentinel.lua')
classes = (M / 'Vg6lc_testharness_classes.mk').read_text()
all_tus = sorted(set(re.findall(r'^[ \t]*(Vg6lc_testharness\w*__DepSet_\w+)[ \t]*\\?[ \t]*$', classes, re.M | re.ASCII)))
verf = (M / 'Vg6lc_testharness__verFiles.dat').read_text()
cmd = re.findall(r'^C "(.*)"$', verf, re.M)[0]
t0 = time.time()
markers = _scan_tu_markers(M, all_tus)
print(f'Scanned {len(all_tus)} TUs in {time.time()-t0:.2f}s -> markers: {markers}', flush=True)
rules, meta = select_policy('Vg6lc_testharness', cmd, plugin, markers=markers, stats=_parse_vlt_stats(M/'Vg6lc_testharness__stats.txt'))
print('Lua rules:', len(rules), 'vltFlags:', meta.get('vltFlags'), 'probes:', len(meta.get('sentinelProbes',[])), flush=True)

core_tus = [n for n in all_tus if class_rules(rules, n.split('__DepSet_')[0])]
headers = {h: (M / f'{h}.h').read_text() for h in {n.split('__DepSet_')[0] for n in core_tus}}
totals = Counter()
tu_hits = Counter()
bytes_saved = Counter()
uvec_hits = wbatch_hits = 0

t1 = time.time()
for n in core_tus:
    src = (M / f'{n}.cpp').read_text()
    cls = n.split('__DepSet_')[0]
    ops = {op for mk, op in class_rules(rules, cls) if mk in src}
    if not ops: continue
    h = headers[cls]
    cur = src
    for op, fn in [
        ('packed-rows', lower),
        ('packed-mux-rows', lower_mux_rows),
        ('tiled-columns', lower_columns),
        ('strided-bit-columns', lower_bit_columns),
        ('circular-age-compare', lower_age_compare),
        ('scatter-eq-mask', lower_scatter_mask),
        ('wide-mux-guard', lower_wide_mux),
    ]:
        if op in ops:
            before = len(cur)
            cur, c = fn(cur, h)
            if c:
                totals[op] += c
                tu_hits[op] += 1
                bytes_saved[op] += (before - len(cur))
                if op == 'circular-age-compare':
                    uvec_hits += cur.count('g6lc_age::mask64(')
                    wbatch_hits += cur.count('uint32_t __Vg6lcW')
print(f'Processed {len(core_tus)} core TUs in {time.time()-t1:.2f}s:', flush=True)
for op in ['packed-rows','packed-mux-rows','tiled-columns','strided-bit-columns','circular-age-compare','scatter-eq-mask','wide-mux-guard']:
    print(f'  {op:22s}: {tu_hits[op]:4d} TUs | {totals[op]:7d} sites | {bytes_saved[op]/1048576:7.2f} MB C++ saved', flush=True)
print(f'  circular-age details: mask64_collapses={uvec_hits} word_batches={wbatch_hits}', flush=True)
