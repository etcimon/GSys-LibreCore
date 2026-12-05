python3 - <<'PY'
import glob, re
from collections import Counter

M = '/opt/testharness/runs/hyp8-sleepgate-aggregate-t1/output/model'
# 1. Inspect what signals in g6lc_core__pi37 are written in 0x44b-triggered functions
#    (i.e. the root causes of 0x44b taint entering g6lc_core!)
root_files = sorted(glob.glob(M + '/Vg6lc_testharness___024root__DepSet_he3e5f5a1__*.cpp'))
core1_0x44b_seq = []
for f in root_files:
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
            if '0x44bU' in guard or '0x800ULL' in guard or '0x30800ULL' in guard:
                if 'gen_core__BRA__1__KET__' in s:
                    cm = re.search(r'(Vg6lc_testharness_g6lc_core\S+?)\(', s)
                    if cm and ('_sequent__' in cm.group(1) or '0x44bU' in guard):
                        core1_0x44b_seq.append((fn, guard[:90], cm.group(1)))

print(f'core1 calls under pure 0x44b or sequent w/ 0x44b: {len(core1_0x44b_seq)}')
for row in core1_0x44b_seq[:20]:
    print(' ', row)

# 2. Check what variables in g6lc_core__pi37 are written by ROOT (cluster/uncore) under 0x44b!
#    Look for TOP__...gen_core__BRA__1... = ... in root fast DepSets
root_writes_to_core1 = Counter()
for f in root_files:
    if '__Slow' in f: continue
    t = open(f).read()
    for m in re.finditer(r'TOP__g6lc_testharness__i_cluster__gen_core__BRA__1__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc\.(\w+)\s*=', t):
        root_writes_to_core1[m.group(1)] += 1
print('\n=== Root writes into core1 struct ===')
for k, v in root_writes_to_core1.most_common(30):
    print(f'  {v:4d}x {k}')

# 3. Also check what signals core1 writes that ROOT reads!
root_reads_from_core1 = Counter()
for f in root_files:
    if '__Slow' in f: continue
    t = open(f).read()
    for m in re.finditer(r'TOP__g6lc_testharness__i_cluster__gen_core__BRA__1__KET____DOT__i_g6lc__gen_std__DOT__i_g6lc\.(\w+)(?!\s*=)', t):
        root_reads_from_core1[m.group(1)] += 1
print('\n=== Root reads from core1 struct ===')
for k, v in root_reads_from_core1.most_common(30):
    print(f'  {v:4d}x {k}')
PY
echo "=== CHECK IN-FLIGHT BUILDS ==="
for t in hyp8-sleepgatefix-aggregate-t1 hyp8-mc-csrfix-aggregate-t1 hyp8-storamic-csrfix-aggregate-t1; do
  echo "--- $t ---"
  ls -la /opt/testharness/runs/$t/output/model/Variane_testharness 2>/dev/null || echo "no binary yet"
  tail -n 3 /opt/testharness/runs/$t/output/model/build.log 2>/dev/null || true
done
