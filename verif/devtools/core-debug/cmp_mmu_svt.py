import json
from pathlib import Path

for label, fn in [('BEFORE', '.devin-tmp/svt-mmu-pmp-before.json'), ('AFTER', '.devin-tmp/svt-mmu-pmp-after.json')]:
    d = json.loads(Path(fn).read_text())
    mods = {i: m['name'] for i, m in enumerate(d['modules'])}
    print(f'=== {label} ===')
    for mid, mname in sorted(mods.items()):
        mp = [p for p in d['paths'] if p['module_id'] == mid]
        mp.sort(key=lambda x: -x['total_fo4'])
        top5 = [(round(p['total_fo4'], 2), p['path_kind'], (p.get('primary_loc') or {}).get('start_line')) for p in mp[:6]]
        print(f'  {mname}: n={len(mp)} max={mp[0]["total_fo4"]:.2f} top6={top5}')
