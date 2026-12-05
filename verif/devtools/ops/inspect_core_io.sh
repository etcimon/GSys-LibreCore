python3 - <<'PY'
import glob, re
from collections import Counter

M = '/opt/testharness/runs/hyp8-sleepgate-aggregate-t1/output/model'
# Check what non-vlSelf (external / vlSymsp) variables are read/written in the top 15 huge 0x30800ULL core1 comb functions
core_files = sorted(glob.glob(M + '/Vg6lc_testharness_g6lc_core__pi37__DepSet_*.cpp'))
target_suffixes = {'__1199', '__1191', '__897', '__225', '__1193', '__541', '__1455', '__813', '__776'}
found = 0
for cf in core_files:
    if '__Slow' in cf: continue
    txt = open(cf).read()
    for suf in target_suffixes:
        m = re.search(rf'VL_INLINE_OPT void (Vg6lc_testharness_g6lc_core\S+?{suf})\(.*?\n(.*?)\n\}}', txt, re.S)
        if not m: continue
        name, body = m.group(1), m.group(2)
        sym_refs = set(re.findall(r'vlSymsp->(\w+(?:\.\w+)?)', body))
        # filter out __Vm_...
        sym_refs = {r for r in sym_refs if not r.startswith('__Vm')}
        print(f'{suf:7s} len={len(body):8d}  vlSymsp_refs({len(sym_refs)})={sorted(sym_refs)[:8]}')
        found += 1

# Also check: in g6lc_core__pi37, WHICH functions read vlSymsp->TOP (uncore/cluster)?
ext_readers = Counter()
ext_writers = Counter()
for cf in core_files:
    if '__Slow' in cf: continue
    txt = open(cf).read()
    for m in re.finditer(r'VL_INLINE_OPT void (Vg6lc_testharness_g6lc_core\S+?)\(.*?\n(.*?)\n\}', txt, re.S):
        name, body = m.group(1), m.group(2)
        if '_nba_comb__' not in name: continue
        # Find assignments to vlSymsp->TOP...
        for wm in re.finditer(r'vlSymsp->(TOP\S*?)\s*=', body):
            ext_writers[wm.group(1)] += 1
        for rm in re.finditer(r'vlSymsp->(TOP\.\w+)', body):
            ext_readers[rm.group(1)] += 1

print('\n=== g6lc_core _nba_comb__ writes to vlSymsp->TOP ===')
for k, v in ext_writers.most_common(20):
    print(f'  {v:4d}x {k}')
print('\n=== g6lc_core _nba_comb__ reads from vlSymsp->TOP (top 20) ===')
for k, v in ext_readers.most_common(20):
    print(f'  {v:4d}x {k}')
PY
