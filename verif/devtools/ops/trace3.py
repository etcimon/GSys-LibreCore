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

# 1. Trace mem_col
src377 = (M / 'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp').read_text()
m = next(bc.ASSIGN.finditer(src377))
s = re.sub(r"\s+", " ", m.group(5).strip())
inner = s[len("(IData)("):-1].strip()
# Peel
def peel(x):
    x = x.strip()
    while x.startswith("(") and x.endswith(")"):
        d = 0; w = True
        for i, c in enumerate(x):
            if c == "(": d += 1
            elif c == ")":
                d -= 1
                if d == 0 and i != len(x) - 1: w = False; break
        if not w: break
        x = x[1:-1].strip()
    return x
def split_or(expr):
    out = []; cur = expr
    while True:
        cur = peel(cur); d = 0; sp = -1
        for i, c in enumerate(cur):
            if c == "(": d += 1
            elif c == ")": d -= 1
            elif c == "|" and d == 0: sp = i; break
        if sp == -1: out.append(cur); break
        out.append(cur[:sp].strip()); cur = cur[sp+1:].strip()
    return out
rt = split_or(inner)
print("MEM_COL raw_terms=", len(rt), "last_head=", rt[-1][:140])
sub = peel(rt[-1])
if sub.startswith("(QData)"): sub = peel(sub[7:])
if sub.startswith("(IData)"): sub = peel(sub[7:])
st = split_or(sub)
print("  sub_terms=", len(st), "st[0]=", st[0][:110], "st[-1]=", st[-1][:110])

# 2. Trace dwait_d
src554 = (M / 'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__554.cpp').read_text()
m5 = next(x for x in sm.SCALAR_ASSIGN.finditer(src554) if "dwait_d" in x.group(2))
s5 = re.sub(r"\s+", " ", m5.group(4).strip())
rt5 = sm._split_top_level(s5, "|")
print("\nDWAIT_D raw_terms=", len(rt5), "last_head=", rt5[-1][:140])
sub5 = sm._strip_casts(rt5[-1])
st5 = sm._split_top_level(sub5, "|")
print("  sub_terms=", len(st5), "st5[0]=", st5[0][:110])
# Check parse on term[0]
t0 = sm._peel_parens(rt5[0])
body0 = sm._strip_casts(t0.rsplit("<<", 1)[0])
oi0 = sm._split_top_level(body0, "|")
scalar_vars = set(re.findall(r"\b[CSI]Data/\*[^*]*\*/\s+(\w+);", H))
for idx, it in enumerate(oi0):
    ap = sm._split_top_level(sm._strip_casts(it), "&")
    mp = sm._parse_mask_bit(ap[0]) if len(ap)==2 else None
    ep = sm._parse_eq_extract(ap[1], widths) if len(ap)==2 else None
    if mp is None or ep is None:
        print(f"  dwait fail at slot_idx={idx}: len(ap)={len(ap)} mp={mp} ep={ep} ap={ap}")
        break

# 3. Trace uvec (__492) & ou (__436) after scalarization
src492 = (M / 'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__492.cpp').read_text()
out492, _ = ac.lower_age_compare(src492)
i = out492.find("g6lc_age::older")
print("\nUVEC after scalarize:")
print(out492[i-60:i+950])
print("  UVEC_STEP matches:", len(list(ac.UVEC_STEP.finditer(out492))))

src436 = (M / 'Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__436.cpp').read_text()
out436, _ = ac.lower_age_compare(src436)
i2 = out436.find("g6lc_age::older")
print("\nOU after scalarize:")
print(out436[i2-60:i2+950])
print("  OU_STEP matches:", len(list(ac.OU_STEP.finditer(out436))))
