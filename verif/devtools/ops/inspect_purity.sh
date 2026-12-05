python3 - <<'PY'
import glob, re
from collections import Counter

M = '/opt/testharness/runs/hyp8-sleepgate-aggregate-t1/output/model'

# 1. Decode trigger indices in word 1 (0x40..0x7f), word 5 (0x140..0x17f)
for f in sorted(glob.glob(M + '/Vg6lc_testharness___024root__DepSet_*__Slow.cpp')):
    t = open(f).read()
    m = re.search(r'void Vg6lc_testharness___024root_+dump_triggers__act.*?^\}', t, re.S|re.M)
    if not m: continue
    lines = m.group(0).splitlines()
    want = {'0x55U','0x57U','0x58U','0x5fU','0x152U','0x153U','0x154U','0x155U','0x15cU','0x44bU','0x44eU','0x44fU','0x450U','0x451U','0x456U','0x457U'}
    print('=== Key trigger definitions ===')
    for i, l in enumerate(lines):
        for w in want:
            if f'at({w})' in l:
                print(w, '->', lines[i+1].strip())

# 2. Check purity of core1's 879 0x30800ULL _nba_comb__ functions
comb_fns = set()
for f in sorted(glob.glob(M + '/Vg6lc_testharness___024root__DepSet_he3e5f5a1__*.cpp')):
    if '__Slow' in f: continue
    t = open(f).read()
    for fn in ('__Vthread__nba__0', '__Vthread__nba__1'):
        m = re.search(rf'void Vg6lc_testharness___024root_+{fn.lstrip("_")}\(.*?^\}}', t, re.S|re.M)
        if not m or len(m.group(0)) < 500: continue
        guard = ''; in_if = False; buf = []
        for line in m.group(0).splitlines()[1:-1]:
            s = line.strip()
            if in_if:
                buf.append(s)
                if s.endswith('{'): guard = ' '.join(buf)[:-1].strip(); in_if = False; buf = []
                continue
            if s.startswith('if ('):
                if s.endswith('{'): guard = s[:-1].strip()
                else: in_if = True; buf = [s]
                continue
            if s == '}': guard = ''; continue
            if '0x30800ULL' in guard:
                cm = re.search(r'(Vg6lc_testharness_g6lc_core\S+?)\(\(&vlSymsp->TOP__g6lc_testharness__i_cluster__gen_core__BRA__1__KET__', s)
                if cm: comb_fns.add(cm.group(1))

pure_cnt = impure_cnt = 0
pure_bytes = impure_bytes = 0
impure_reasons = Counter()
for cf in glob.glob(M + '/Vg6lc_testharness_g6lc_core__pi37__DepSet_*.cpp'):
    if '__Slow' in cf: continue
    txt = open(cf).read()
    for m in re.finditer(r'VL_INLINE_OPT void (Vg6lc_testharness_g6lc_core\S+?)\(.*?\n(.*?)\n\}', txt, re.S):
        name, body = m.group(1), m.group(2)
        if name not in comb_fns: continue
        bad = [k for k in ('VL_STOP_MT', 'VL_WRITEF', 'VL_FINISH_MT', 'VL_FATAL_MT', 'sc_time_stamp') if k in body]
        if bad:
            impure_cnt += 1
            impure_bytes += len(body)
            for b in bad: impure_reasons[b] += 1
        else:
            pure_cnt += 1
            pure_bytes += len(body)

print(f'\n=== Purity of core1 0x30800ULL _nba_comb__ functions ===')
print(f'Pure:   {pure_cnt:4d} fns, {pure_bytes:12,d} bytes')
print(f'Impure: {impure_cnt:4d} fns, {impure_bytes:12,d} bytes  reasons={dict(impure_reasons)}')
PY
