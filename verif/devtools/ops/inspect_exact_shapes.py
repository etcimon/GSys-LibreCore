#!/usr/bin/env python3
import re
from pathlib import Path

M = Path("/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model")

def dump_stmt(fp, pat, count=2):
    txt = fp.read_text(errors="replace")
    print(f"\n=== {fp.name} :: {pat} ===")
    pos = 0
    for n in range(count):
        m = re.search(pat, txt[pos:])
        if not m: break
        s = pos + m.start()
        e = txt.find(";", s)
        print(f"  [match {n}] len={e-s+1}:")
        print(txt[s:min(e+1, s+900)])
        if e - s > 900:
            print("  ... TAIL:", txt[e-250:e+1])
        pos = e + 1

# 1. mem_col even and odd word
dump_stmt(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp", r"    vlSelf->__PVT__[^;]*mem_col\[0x1f0U\]\s*=", 1)
dump_stmt(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__377.cpp", r"    vlSelf->__PVT__[^;]*mem_col\[0x1f1U\]\s*=", 1)

# 2. age_col even and odd word
dump_stmt(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__782.cpp", r"    vlSelf->__PVT__[^;]*age_col\[0x16U\]\s*=", 1)
dump_stmt(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__782.cpp", r"    vlSelf->__PVT__[^;]*age_col\[0x17U\]\s*=", 1)

# 3. gen_unres_e complete entry (check start to end of one uvec)
fp492 = M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__492.cpp"
txt492 = fp492.read_text(errors="replace")
print("\n=== gen_unres_e (__492.cpp) first 60 lines after // Body ===")
lines492 = txt492.splitlines()
bi = next(i+1 for i, l in enumerate(lines492) if "// Body" in l)
# Print around first uvec init (0U)
for i, l in enumerate(lines492):
    if "uvec" in l and "=" in l:
        print(f"  line {i}:")
        print("\n".join("  " + x for x in lines492[max(0,i-15):i+25]))
        break

# 4. unnamedblk12.ou around first init (= 0U)
fp436 = M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__436.cpp"
lines436 = fp436.read_text(errors="replace").splitlines()
print("\n=== unnamedblk12.ou (__436.cpp) ===")
for i, l in enumerate(lines436):
    if "unnamedblk12__DOT__ou = 0U" in l or "unnamedblk12__DOT__ou" in l:
        print(f"  line {i}:")
        print("\n".join("  " + x for x in lines436[max(0,i-3):i+35]))
        break

# 5. dwait_d complete bit 63 and bit 62
fp554 = M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__554.cpp"
txt554 = fp554.read_text(errors="replace")
m554 = re.search(r"    vlSelf->__PVT__[^;]*dwait_d\s*=", txt554)
if m554:
    s = m554.start()
    e = txt554.find(";", s)
    print(f"\n=== dwait_d (__554.cpp) len={e-s+1} ===")
    print("  HEAD:", txt554[s:s+900])
    print("  TAIL:", txt554[e-500:e+1])

# 6. rob_d and mem_n
dump_stmt(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__852.cpp", r"    vlSelf->__PVT__[^;]*mem_n\[0U\]\s*=", 1)
dump_stmt(M / "Vg6lc_testharness_g6lc_core__pi37__DepSet_h7486aa93__852.cpp", r"    vlSelf->__PVT__[^;]*mem_n\[1U\]\s*=", 1)
