import json
from pathlib import Path

d = json.loads(Path('.devin-tmp/svt-rc5b.json').read_text())
paths = d.get('paths', [])
print('sample path:', json.dumps(paths[0], indent=2)[:800])
print('cross_module_paths count:', len(d.get('cross_module_paths', [])))
if d.get('cross_module_paths'):
    print('sample cross:', json.dumps(d['cross_module_paths'][0], indent=2)[:600])

def mod_of(p):
    return p.get('module') or p.get('module_name') or (p.get('start') or {}).get('module') or ''

print('\n--- commit_ready / commit_tid / valid_i in paths ---')
for p in paths:
    s = json.dumps(p)
    if any(k in s for k in ('commit_ready', 'commit_tid_in_s1', 'commit_tid_present', 's1_tid', 's1_v')):
        print(f"mod={p.get('module') or p.get('scope')} fo4={p.get('total_fo4', p.get('fo4'))} "
              f"kind={p.get('kind')} src={p.get('source', p.get('from'))} -> dst={p.get('sink', p.get('to'))} "
              f"chain={p.get('chain', p.get('hops'))}")

print('\n--- top 10 paths per module ---')
by_mod = {}
for p in paths:
    m = p.get('module') or p.get('scope') or '?'
    by_mod.setdefault(m, []).append(p)
for m, mp in sorted(by_mod.items()):
    mp.sort(key=lambda x: -(x.get('total_fo4') or x.get('fo4') or 0))
    print(f'\n=== {m} ({len(mp)} paths) ===')
    for p in mp[:8]:
        print(f"  fo4={p.get('total_fo4', p.get('fo4'))} kind={p.get('kind')} {p.get('source', p.get('from'))} -> {p.get('sink', p.get('to'))}")
