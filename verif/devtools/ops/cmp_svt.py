import json
from pathlib import Path

for label, fn in [('BEFORE', '.devin-tmp/svt-rc5b.json'), ('AFTER', '.devin-tmp/svt-rc5b-after.json')]:
    d = json.loads(Path(fn).read_text())
    sb_id = next(i for i, m in enumerate(d['modules']) if m['name'] == 'store_buffer')
    mp = [p for p in d['paths'] if p['module_id'] == sb_id and 565 <= (p.get('primary_loc') or {}).get('start_line', 0) <= 615]
    mp.sort(key=lambda x: -x['total_fo4'])
    print(f'=== {label} (store_buffer lines 565..615) ===')
    for p in mp:
        loc = p.get('primary_loc') or {}
        print(f"  fo4={p['total_fo4']:6.2f} kind={p['path_kind']:8s} line={loc.get('start_line')} "
              f"class={p['path_class']:14s} note={p.get('class_note','')}")
