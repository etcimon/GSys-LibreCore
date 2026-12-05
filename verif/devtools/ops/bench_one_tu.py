#!/usr/bin/env python3
import sys, time
from pathlib import Path

sys.path.insert(0, '/tmp/clkskip-work/sentinel_tools/verif/regress/remote')
from g6lc_pack_bit_columns import lower_bit_columns
from g6lc_pack_age_compare import lower_age_compare
from g6lc_pack_scatter_mask import lower_scatter_mask
from g6lc_pack_wide_mux import lower_wide_mux
from g6lc_pack_generated_rows import lower

M = Path('/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model')
H = (M / 'Vg6lc_testharness_g6lc_core__pi37.h').read_text()

cases = [
    ("mem_col (__377)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp", lower_bit_columns),
    ("age_col (__782)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__782.cpp", lower_bit_columns),
    ("vio_age_d (__418)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__418.cpp", lower_age_compare),
    ("gen_unres_e (__492)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__492.cpp", lower_age_compare),
    ("unnamedblk12.ou (__436)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__436.cpp", lower_age_compare),
    ("dwait_d (__554)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__554.cpp", lower_scatter_mask),
    ("mem_n (__852)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__852.cpp", lower_wide_mux),
    ("rob_d (__1087)", "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__1087.cpp", lower_wide_mux),
]
for label, fn, func in cases:
    p = M / fn
    if not p.is_file():
        print(f"  {label:24s}: MISSING", flush=True); continue
    src = p.read_text()
    t0 = time.time()
    out, hits = func(src, H)
    dt = time.time() - t0
    extra = ""
    if func is lower_age_compare:
        extra = f" mask64={out.count('g6lc_age::mask64(')} wbatch={out.count('uint32_t __Vg6lcW')}"
    print(f"  {label:24s}: {dt:6.2f}s | hits={hits:6d} | saved={(len(src)-len(out))/1024:9.1f} KB{extra}", flush=True)
