import json
from collections import defaultdict

d = json.loads(open('.devin-tmp/svt-hyp8-board-before.json').read())
by_m = defaultdict(list)
for p in d['paths']:
    m = p['startpoint'].split('.')[0]
    by_m[m].append(p)
skip = ('fpnew_', 'ct_vfdsu', 'pa_fdsu', 'pa_fpu', 'fmalza', 'divsqrt', 'norm_div_sqrt', 'hpdcache_', 'g6lc_hpdcache', 'copro_')
rows = sorted(
    ((max(x['total_fo4'] for x in v), m, max(v, key=lambda x: x['total_fo4']))
     for m, v in by_m.items() if not m.startswith(skip)),
    reverse=True,
)
for i, (fo4, m, p) in enumerate(rows[15:45], 16):
    loc = p.get('primary_loc') or {}
    f = (loc.get('file') or '').split('core\\')[-1].split('core/')[-1]
    print(f'{i:2d}. {m:28s} {fo4:6.2f} FO4  nodes={p["node_count"]:3d}  {f}:{loc.get("start_line")}')
