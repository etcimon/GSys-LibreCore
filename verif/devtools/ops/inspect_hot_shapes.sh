python3 - <<'PY'
import glob, re, subprocess
M = '/opt/testharness/runs/hyp8-mc-csrfix-aggregate-t1/output/model'
print('=== hyp8-mc-csrfix manifest ===')
try:
    print(open(M + '/hyp8-packed-tiled/manifest.json').read()[:800])
except Exception as e:
    print('no manifest:', e)

# Top 20 largest symbols in Variane_testharness via nm -S
out = subprocess.check_output(['nm', '-S', '--defined-only', M + '/Variane_testharness'], text=True)
syms = []
for line in out.splitlines():
    p = line.split()
    if len(p) >= 4 and p[2] in ('T', 't', 'W', 'w'):
        syms.append((int(p[1], 16), p[3]))
syms.sort(reverse=True)
print('\n=== Top 25 largest .text symbols in hyp8-mc-csrfix (packed-tiled + PGO) ===')
for sz, name in syms[:25]:
    print(f'  {sz:8d} B  {name[:115]}')

# Sample one t1_fmk_s assignment from hyp8-mc-csrfix (untuned vs tuned)
for f in sorted(glob.glob(M + '/Vg6lc_testharness_g6lc_core__pi37__DepSet_*.cpp')):
    if '__Slow' in f: continue
    t = open(f).read()
    m = re.search(r'^    vlSelf->__PVT__[^\n]*t1_fmk_s[^\n]* = [^\n;]+;', t, re.M)
    if m:
        print('\n=== Sample t1_fmk_s assignment (len=', len(m.group(0)), ') from', f.split('/')[-1], '===')
        print(m.group(0)[:500])
        break

# Sample one rob_d assignment
for f in sorted(glob.glob(M + '/Vg6lc_testharness_g6lc_core__pi37__DepSet_*.cpp')):
    if '__Slow' in f: continue
    t = open(f).read()
    m = re.search(r'^    vlSelf->__PVT__[^\n]*rob_d[^\n]* = [^\n;]+;', t, re.M)
    if m and len(m.group(0)) > 200:
        print('\n=== Sample rob_d assignment (len=', len(m.group(0)), ') from', f.split('/')[-1], '===')
        print(m.group(0)[:500])
        break
PY
