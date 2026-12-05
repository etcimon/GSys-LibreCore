python3 - <<'PY'
import glob, re
from collections import Counter, defaultdict

M = '/opt/testharness/runs/hyp8-sleepgate-aggregate-t1/output/model'

# 1. Inspect the 29 impure core1 0x30800ULL comb functions: what makes them impure?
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

# 2. Check what variables core1's _nba_comb__ functions write, and whether root or _eval_act or _eval_triggers reads them!
root_text = ''
for f in sorted(glob.glob(M + '/Vg6lc_testharness___024root__DepSet_he3e5f5a1__*.cpp')):
    if '__Slow' in f: continue
    root_text += open(f).read()

# All core1 member names referenced in root fast files (triggers, act, ico, nba)
root_core1_refs = set(re.findall(r'TOP__g6lc_testharness__i_cluster__gen_core__BRA__1__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc\.(\w+)', root_text))
print(f'Distinct core1 members touched directly by root fast files: {len(root_core1_refs)}')
print('Sample non-__Vsampled root refs into core1:', sorted([r for r in root_core1_refs if not r.startswith('__Vsampled')])[:25])

# Check how many of the 879 comb_fns write ANY variable in root_core1_refs, and inspect impure snippets
writes_root_ref = 0
impure_samples = []
for cf in glob.glob(M + '/Vg6lc_testharness_g6lc_core__pi37__DepSet_*.cpp'):
    if '__Slow' in cf: continue
    txt = open(cf).read()
    for m in re.finditer(r'VL_INLINE_OPT void (Vg6lc_testharness_g6lc_core\S+?)\(.*?\n(.*?)\n\}', txt, re.S):
        name, body = m.group(1), m.group(2)
        if name not in comb_fns: continue
        lhs = set(re.findall(r'vlSelf->(\w+)(?:\[[^\]]+\])?\s*=', body))
        overlap = lhs & root_core1_refs
        if overlap:
            writes_root_ref += 1
        if 'VL_WRITEF' in body and len(impure_samples) < 5:
            wm = re.search(r'VL_WRITEF\([^\n]+', body)
            impure_samples.append((name.split('__')[-1], wm.group(0)[:140] if wm else ''))

print(f'Of {len(comb_fns)} core1 0x30800ULL comb fns, only {writes_root_ref} write a var directly touched by root!')
print('Sample impure VL_WRITEF in those 29 fns:')
for s in impure_samples:
    print(' ', s)

# 3. Also inspect t1_fmk_s and rob_d in hyp8-mc-csrfix
M2 = '/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model'
print('\n=== hyp8-mc-csrfix packed-tiled summary ===')
import json
man = json.loads(open(M2 + '/hyp8-packed-tiled/manifest.json').read())
print(json.dumps(man['summary'], indent=2))
for pat in ('t1_fmk_s', 't1_mk_s', 'rob_d'):
    hits = 0
    sample = None
    for cf in glob.glob(M2 + '/Vg6lc_testharness_g6lc_core__pi37__DepSet_*.cpp'):
        if '__Slow' in cf: continue
        t = open(cf).read()
        if pat not in t: continue
        for m in re.finditer(rf'^[ ]+vlSelf->\w*{pat}\w*(?:\[\d+U\])?\s*=\s*[^;]+;', t, re.M):
            hits += 1
            if sample is None and len(m.group(0)) > 150:
                sample = (cf.split('/')[-1], len(m.group(0)), m.group(0)[:400])
    print(f'Pattern {pat}: {hits} assigns; sample={sample}')
PY
