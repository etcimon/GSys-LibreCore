python3 - <<'PY'
import glob, re
from collections import Counter
M = '/opt/testharness/runs/hyp8-sleepgate-aggregate-t1/output/model'
# Find the exact names of core1 comb functions guarded by 0x30800ULL (0x44b + 0x450 + 0x451)
comb_fns = []
for f in sorted(glob.glob(M + '/Vg6lc_testharness___024root__DepSet_he3e5f5a1__*.cpp')):
    if '__Slow' in f: continue
    t = open(f).read()
    for fn in ('__Vthread__nba__0', '__Vthread__nba__1'):
        m = re.search(rf'void Vg6lc_testharness___024root_+{fn.lstrip("_")}\(.*?^\}}', t, re.S|re.M)
        if not m or len(m.group(0)) < 500: continue
        body = m.group(0)
        guard = ''
        in_if = False
        buf = []
        for line in body.splitlines()[1:-1]:
            s = line.strip()
            if in_if:
                buf.append(s)
                if s.endswith('{'):
                    guard = ' '.join(buf)[:-1].strip(); in_if = False; buf = []
                continue
            if s.startswith('if ('):
                if s.endswith('{'): guard = s[:-1].strip()
                else: in_if = True; buf = [s]
                continue
            if s == '}': guard = ''; continue
            if '0x30800ULL' in guard:
                cm = re.search(r'(Vg6lc_testharness_g6lc_core\S+?)\(\(&vlSymsp->TOP__g6lc_testharness__i_cluster__gen_core__BRA__1__KET__', s)
                if cm:
                    comb_fns.append(cm.group(1))

print(f'core1 comb fns under 0x30800ULL: {len(comb_fns)} (unique: {len(set(comb_fns))})')
# Also check total size of core1 comb functions fired by 0x44b vs skipped
core_files = glob.glob(M + '/Vg6lc_testharness_g6lc_core__pi37__DepSet_*.cpp')
fn_sizes = {}
fn_targets = {}
for cf in core_files:
    if '__Slow' in cf: continue
    txt = open(cf).read()
    for m in re.finditer(r'VL_INLINE_OPT void (Vg6lc_testharness_g6lc_core\S+?)\(.*?\n(.*?)\n\}', txt, re.S):
        name, b = m.group(1), m.group(2)
        fn_sizes[name] = len(b)
        if name in set(comb_fns):
            lhs = re.findall(r'vlSelf->(__PVT__\w+)', b)
            fn_targets[name] = lhs[:3]

sizes = sorted([(fn_sizes.get(n, 0), n) for n in set(comb_fns)], reverse=True)
print(f'Total chars of core1 0x30800ULL comb fns: {sum(s for s,_ in sizes):,}')
for s, n in sizes[:25]:
    print(f'  {s:8d} B  {n.split("__DOT__i_g6lc__")[-1]:20s}  lhs={fn_targets.get(n, [])[:2]}')

# Compare against ALL comb fns of core1
all_comb_size = sum(v for k, v in fn_sizes.items() if '_nba_comb__' in k)
all_seq_size = sum(v for k, v in fn_sizes.items() if '_nba_sequent__' in k)
print(f'ALL core __pi37 fast _nba_comb__ total chars: {all_comb_size:,}')
print(f'ALL core __pi37 fast _nba_sequent__ total chars: {all_seq_size:,}')
PY
