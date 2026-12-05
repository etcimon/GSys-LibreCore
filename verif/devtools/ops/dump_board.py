import json
from collections import defaultdict

d = json.loads(open('.devin-tmp/svt-hyp8-board-before.json').read())
by_m = defaultdict(list)
for p in d['paths']:
    m = p['startpoint'].split('.')[0]
    by_m[m].append(p)
rows = sorted(
    ((max(x['total_fo4'] for x in v), m, max(v, key=lambda x: x['total_fo4'])) for m, v in by_m.items()),
    reverse=True,
)
print(f'Total modules={len(rows)} paths={len(d["paths"])}')
print('=== TOP 35 ALL HYP8 MODULES ===')
for i, (fo4, m, p) in enumerate(rows[:35], 1):
    loc = p.get('primary_loc') or ''
    print(f'{i:2d}. {m:30s} {fo4:6.2f} FO4  nodes={p["node_count"]:3d}  {p["startpoint"]} -> {p["endpoint"]}  [{loc}]')

print('\n=== TOP 25 NON-CVFPU HYP8 CORE/CACHE MODULES ===')
skip = ('fpnew_', 'ct_vfdsu', 'pa_fdsu', 'pa_fpu', 'fmalza', 'divsqrt')
core_rows = [r for r in rows if not r[1].startswith(skip)]
for i, (fo4, m, p) in enumerate(core_rows[:25], 1):
    loc = p.get('primary_loc') or ''
    print(f'{i:2d}. {m:30s} {fo4:6.2f} FO4  nodes={p["node_count"]:3d}  {p["startpoint"]} -> {p["endpoint"]}  [{loc}]')
