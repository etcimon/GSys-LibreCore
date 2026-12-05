import json
from pathlib import Path

d = json.loads(Path('.devin-tmp/svt-rc5b.json').read_text())
mods = {i: m['name'] for i, m in enumerate(d['modules'])}
print('modules:', mods)
print('\ncross_module_paths:', json.dumps(d['cross_module_paths'], indent=2))

for mid, mname in mods.items():
    mp = [p for p in d['paths'] if p['module_id'] == mid]
    mp.sort(key=lambda x: -x['total_fo4'])
    print(f'\n=== {mname} (n={len(mp)}, top 15) ===')
    for p in mp[:15]:
        loc = p.get('primary_loc') or {}
        print(f"  fo4={p['total_fo4']:6.2f} kind={p['path_kind']:8s} line={loc.get('start_line')} "
              f"{p['startpoint']} -> {p['endpoint']} class={p['path_class']} note={p.get('class_note','')[:60]}")
    if mname == 'store_buffer':
        print('\n--- store_buffer paths near lines 570..610 ---')
        for p in mp:
            loc = p.get('primary_loc') or {}
            ln = loc.get('start_line') or 0
            if 565 <= ln <= 615:
                print(f"  fo4={p['total_fo4']:6.2f} kind={p['path_kind']:8s} line={ln} "
                      f"{p['startpoint']} -> {p['endpoint']} class={p['path_class']} note={p.get('class_note','')}")
