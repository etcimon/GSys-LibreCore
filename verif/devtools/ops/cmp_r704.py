import json
b = json.loads(open('.devin-tmp/svt-hyp8-board-before.json').read())
a = json.loads(open('.devin-tmp/svt-r704-after.json').read())
for m in ('g6lc_bp_loop', 'wt_dcache_ctrl', 'g6lc_memdep'):
    bf = max(p['total_fo4'] for p in b['paths'] if p['startpoint'].split('.')[0] == m)
    af = max(p['total_fo4'] for p in a['paths'] if p['startpoint'].split('.')[0] == m)
    print(f'{m:18s} {bf:5.2f} -> {af:5.2f} FO4  ({af-bf:+5.2f})')
