#!/usr/bin/env python3
import re, sys
from pathlib import Path
sys.path.insert(0, '/tmp/clkskip-work/sentinel_tools/verif/regress/remote')
import g6lc_pack_bit_columns as bc
import g6lc_pack_age_compare as ac
import g6lc_pack_scatter_mask as sm

M = Path('/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model')
H = (M / 'Vg6lc_testharness_g6lc_core__pi37.h').read_text()
widths = {k: int(w) for w, k in re.findall(r"VlWide<(\d+)>/\*[^*]*\*/\s+(\w+);", H)}

# 1. Debug mem_col
src377 = (M / 'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp').read_text()
m = next(bc.ASSIGN.finditer(src377))
print("MEM_COL first assign:", m.group(2), "len=", len(m.group(5)), "dst_w=", int(m.group(4)[:-1],0), "width=", widths.get(m.group(3)))
s = re.sub(r"\s+", " ", m.group(5).strip())
print("  head:", s[:180])
print("  tail:", s[-180:])
p = bc.parse_bit_concat_word(m.group(5), m.group(3), widths)
print("  parse result:", "NONE" if p is None else (p[0], len(p[1]), p[1][:4], p[2][:4] if p[2] else None))
if p is None:
    # Step-by-step why None:
    cs = m.group(5).replace("vlSelf->", "")
    print("  bad chars:", [b for b in ("?", "~", "^", "+", "-", "*", "/", "==", "!=", "<=", ">=", "&&", "||", ",") if b in cs])

# 2. Debug age_col
src782 = (M / 'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__782.cpp').read_text()
m2 = next(bc.ASSIGN.finditer(src782))
p2 = bc.parse_bit_concat_word(m2.group(5), m2.group(3), widths)
print("\nAGE_COL first assign:", m2.group(2), "parse=", "NONE" if p2 is None else (p2[0], len(p2[1]), p2[1][:8]))

# 3. Debug ooo_age_older (__418 and __492)
for nm in ('418', '492'):
    src = (M / f'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__{nm}.cpp').read_text()
    mc = list(ac.AGE_BLOCK_CONST_A.finditer(src))
    mv = list(ac.AGE_BLOCK_VAR_A.finditer(src))
    print(f"\nAGE __{nm}: const_matches={len(mc)} var_matches={len(mv)}")
    if not mc and not mv:
        i = src.find("__Vfunc_ooo_age_older__")
        print("  snippet:", repr(src[max(0,i-20):i+950]))
    else:
        raw = [("const", x) for x in mc] + [("var", x) for x in mv]
        print("  safe_ids count:", len(ac._safe_temp_ids(src, raw)))
        if raw and not ac._safe_temp_ids(src, raw):
            fid = raw[0][1].group("id")
            from collections import Counter
            cnt = Counter(re.findall(r"__Vfunc_ooo_age_older__(\d+)__(cp|a|b|am|bm|cm)\b", src))
            print(f"  counts for fid={fid}:", {k[1]: v for k, v in cnt.items() if k[0] == fid})

# 4. Debug dwait_d (__554)
src554 = (M / 'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__554.cpp').read_text()
m5 = next(x for x in sm.SCALAR_ASSIGN.finditer(src554) if "dwait_d" in x.group(2))
s5 = re.sub(r"\s+", " ", m5.group(4).strip())
t5 = sm._split_top_level(s5, "|")
print(f"\nDWAIT_D: dst={m5.group(3)} top_terms={len(t5)}")
if t5:
    t0 = sm._peel_parens(t5[0])
    print("  term[0] head:", t0[:260])
    print("  term[0] tail:", t0[-120:])
    # check or_items of term[0]
    body = sm._strip_casts(t0.rsplit("<<", 1)[0])
    oi = sm._split_top_level(body, "|")
    print(f"  term[0] or_items={len(oi)}: item[0]={oi[0][:140]} item[-1]={oi[-1][:140]}")
    for k, it in enumerate(oi[:3]):
        ap = sm._split_top_level(sm._strip_casts(it), "&")
        print(f"    item[{k}] and_parts={len(ap)}:", [x[:70] for x in ap])
